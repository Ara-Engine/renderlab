// ============================================================================================
// Renderlab Unified Full-Res ReSTIR DI (Slice 2 — docs/design-core-pipeline.md)
// Replaces the legacy 6-pass fg_direct_* stack (and its 64-emitter cap) AND the O(N_lights)
// brute-force local-light shadow loops (4 rays/light RT, 108 depth loads/light Non-RT PCSS)
// with constant O(1) full-res ReSTIR DI across ALL analytical point/spot lights AND ALL
// emissive area triangles (1..100,000+) on both HardwareRt and NonRt:
//   1) rdi_sample   (full-res, 1 ray/px): unified RIS + Chiang terminator lift + visibility
//                                         + independent temporal reservoir (rbank -> wbank)
//   2) rdi_spatial  (full-res, <=1 ray/px): 4-neighbor exact Wyman 2021 Pairwise MIS
//                                         + 1 visibility check + non-feedback temporal EMA
//   3) rdi_filter_1..2 (standard, step=1,3) or rdi_filter_1..4 (rdi_wide, step=1,2,4,8):
//      penumbra-gated geometry/plane-locked à-trous with zero-matmul linear ray reconstruction
//      and zero-spill direct bounce-SH commit into gi_prepared + rdi_local tail.
//
// Group 2 layout (4 storage buffers, exact match with legacy direct_group):
//   binding 30: fg_requests  (ray counters)
//   binding 31: fg_state     (42-word frame header)
//   binding 32: rdi_res_buf  (2 banks x n_px x 24 B: full-res guide + f32 reservoir)
//   binding 33: rdi_hist_buf (3 banks x n_px x 16 B: temporal EMA + à-trous ping-pong)
// ============================================================================================

@group(2) @binding(32) var<storage,read_write> rdi_res_buf:array<vec2<u32>>;
@group(2) @binding(33) var<storage,read_write> rdi_hist_buf:array<vec4<u32>>;

const RDI_EMPTY:u32=0xffffffffu;
const RDI_M_MAX:u32=12u;
const RDI_TAU:f32=6.283185307179586;
// Exposure-normalized display-linear visibility floor (~0.35 of one 8-bit sRGB code).
// Because all p_hat values are already scaled by `lighting.exposure`, dark night scenes stay
// ~100x-1500x above this threshold while invisible sub-LSB distant emitters/lights trace 0 rays.
const RDI_MIN_VIS_LUM:f32=3e-4;

fn rdi_local_lights_changed()->bool { return (fg_state[0]&64u)!=0u; }
fn rdi_has_local_lights()->bool { return (fg_state[0]&128u)!=0u; }
fn rdi_is_wide()->bool { return (fg_state[0]&256u)!=0u; }
fn rdi_local_intensity_changed()->bool { return (fg_state[0]&512u)!=0u; }
fn rdi_has_emitters()->bool { return fg_direct_allowed() && gi_word(GI_H_EMITTER_COUNT)>0u; }
fn rdi_light_moved(light_id:u32, is_emissive:bool)->bool {
    if light_id==RDI_EMPTY { return false; }
    if is_emissive { return fg_emitter_moved(); }
    if light_id<128u {
        return (fg_state[42u+(light_id>>5u)]&(1u<<(light_id&31u)))!=0u;
    }
    return rdi_local_lights_changed();
}

fn rdi_local_fade(word:u32, visibility:f32)->f32 {
    let fade=word>>24u;
    if fade==0u { return visibility; }
    return mix(1.0,visibility,f32(fade)/255.0);
}

fn rdi_oct16_encode(n:vec3<f32>)->u32 {
    let l1=max(abs(n.x)+abs(n.y)+abs(n.z),1e-8);
    var p=n.xy/l1;
    if n.z<0.0 { p=(vec2<f32>(1.0)-abs(p.yx))*select(vec2<f32>(-1.0),vec2<f32>(1.0),p>=vec2<f32>(0.0)); }
    let q=vec2<u32>(clamp(round((p*0.5+vec2<f32>(0.5))*254.0),vec2<f32>(0.0),vec2<f32>(254.0)));
    return q.x|(q.y<<8u);
}

fn rdi_oct16_decode(bits:u32)->vec3<f32> {
    let p=vec2<f32>(f32(bits&255u),f32((bits>>8u)&255u))*(2.0/254.0)-vec2<f32>(1.0);
    var n=vec3<f32>(p.x,p.y,1.0-abs(p.x)-abs(p.y));
    let t=max(-n.z,0.0);
    n.x+=select(t,-t,n.x>=0.0);
    n.y+=select(t,-t,n.y>=0.0);
    return normalize(n);
}

fn rdi_ph8(placement:u32)->u32 {
    if placement==0u { return 0u; }
    return (((placement*0x9e3779b1u)>>24u)&254u)|1u;
}

fn rdi_exp_ratio()->f32 {
    let prev_exp=bitcast<f32>(fg_state[41u]);
    if !(prev_exp>1e-30) { return 1.0; }
    return clamp(lighting.exposure/prev_exp,1e-4,1e4);
}

fn rdi_prepare_cluster(world:vec3<f32>) {
    rl_light_list.z=0u;
    if rl_light_frame.info.y==0u { return; }
    let c=rl_light_cell(world).x;
    if c>=LC_CLUSTERS { return; }
    rl_light_list=vec3<u32>(c,rl_cluster_word(c,0u)&0xffffu,1u);
}

// Reconstruct full surface including Chiang et al. 2019 convex smooth-mesh shadow terminator
// lift (`shadow_world`) so local-light shadows match primary_shade_pixel on curved spheres/meshes.
struct RdiSurface {
    world:vec3<f32>,
    shadow_world:vec3<f32>,
    prev_world:vec3<f32>,
    normal:vec3<f32>,
    shading:vec3<f32>,
    epsilon:f32,
    placement:u32,
    moved:bool,
    dist:f32,
};

fn rdi_surface(id:vec2<u32>, size:vec2<u32>)->RdiSurface {
    var s:RdiSurface;
    if any(id>=size) || any(id>=primary_region.zw) || any(id<primary_region.xy) { return s; }
    if textureLoad(primary_tiles,id/PRIMARY_TILE,0).x==0u { return s; }
    let record=textureLoad(primary_hit,vec2<i32>(id),0);
    if record.x==0u { return s; }
    let hit=primary_decode(record);
    let ta=primary_input(hit.batch,hit.ia,hit.placement);
    let tb=primary_input(hit.batch,hit.ib,hit.placement);
    let tc=primary_input(hit.batch,hit.ic,hit.placement);
    let w=vec3<f32>(1.0-hit.bary.x-hit.bary.y,hit.bary);
    let local_p=receiver_point(ta.position,tb.position,tc.position,w);
    s.world=world_position(local_p,hit.placement).xyz;
    let half=arrayLength(&models)/2u;
    var rigid_moved=false;
    s.prev_world=s.world;
    if hit.placement<half {
        let cur_m=models[hit.placement];
        let prev_m=models[half+hit.placement];
        let eps=vec4<f32>(1e-5);
        rigid_moved=any(abs(cur_m[0]-prev_m[0])>eps)
            || any(abs(cur_m[1]-prev_m[1])>eps)
            || any(abs(cur_m[2]-prev_m[2])>eps)
            || any(abs(cur_m[3]-prev_m[3])>eps);
        if rigid_moved { s.prev_world=(prev_m*vec4<f32>(local_p,1.0)).xyz; }
    }
    s.moved=rigid_moved || batch_skinned(primary_batch_info(hit.batch));
    let g_raw=primary_geometric(ta.position,tb.position,tc.position,hit.placement);
    let g=unit_normal(g_raw);
    let viewed_front=dot(g,lighting.eye-s.world)>=0.0;
    s.normal=select(-g,g,viewed_front);
    let va=vertex_output(ta);
    let vb=vertex_output(tb);
    let vc=vertex_output(tc);
    let n_interp=va.normal*w.x+vb.normal*w.y+vc.normal*w.z;
    s.shading=select(s.normal,unit_normal(n_interp),dot(n_interp,n_interp)>1e-12);
    if dot(s.shading,s.normal)<0.0 { s.shading=-s.shading; }
    s.shadow_world=s.world;
    if min(dot(va.normal,g),min(dot(vb.normal,g),dot(vc.normal,g)))>0.20 {
        let pa=va.world;let pb=vb.world;let pc=vc.world;
        let min_curve=min(
            min(dot(pb-pa,va.normal),dot(pc-pa,va.normal)),
            min(min(dot(pa-pb,vb.normal),dot(pc-pb,vb.normal)),min(dot(pa-pc,vc.normal),dot(pb-pc,vc.normal))),
        );
        if min_curve<-1e-6 {
            let da=min(dot(s.world-pa,va.normal),0.0);
            let db=min(dot(s.world-pb,vb.normal),0.0);
            let dc=min(dot(s.world-pc,vc.normal),0.0);
            let lift_raw=-0.5*(da*va.normal*w.x+db*vb.normal*w.y+dc*vc.normal*w.z);
            if dot(lift_raw,g)>0.0 { s.shadow_world=s.world+lift_raw; }
        }
    }
    s.epsilon=primary_epsilon(array<vec3<f32>,3>(ta.position,tb.position,tc.position),hit.placement);
    s.placement=record.x;
    let ray=primary_ray(id,size);
    s.dist=length(s.world-ray.near);
    return s;
}

// ---- Half-res reservoir + guide storage (24 B/half-px = 3 vec2<u32>, 2 banks) ----
struct RdiGuide {
    dist:f32,
    normal:vec3<f32>,
    ph:u32,
    subpx:u32,
    valid:bool,
};

struct RdiReservoir {
    light_id:u32,
    is_emissive:bool,
    m:u32,
    u_packed:u32,
    w_out:f32,
    p_hat:f32,
};

fn rdi_half_size(size:vec2<u32>)->vec2<u32> {
    return (size+vec2<u32>(1u))>>vec2<u32>(1u);
}

fn rdi_subpx_xy(cell:vec2<u32>, subpx:u32, size:vec2<u32>)->vec2<u32> {
    return min(cell*2u+vec2<u32>(subpx&1u,subpx>>1u),size-vec2<u32>(1u));
}

fn rdi_res_at(bank:u32, at:u32, half_px:u32)->u32 {
    return (bank*half_px+at)*3u;
}

fn rdi_load_guide(bank:u32, at:u32, half_px:u32)->RdiGuide {
    let w=rdi_res_buf[rdi_res_at(bank,at,half_px)];
    let dist=bitcast<f32>(w.x);
    if !(dist>0.0) { return RdiGuide(0.0,vec3<f32>(0.0,1.0,0.0),0u,0u,false); }
    return RdiGuide(dist,rdi_oct16_decode(w.y),(w.y>>16u)&255u,(w.y>>29u)&3u,true);
}

fn rdi_load_res(bank:u32, at:u32, half_px:u32)->RdiReservoir {
    let idx=rdi_res_at(bank,at,half_px);
    let a=rdi_res_buf[idx];
    let b=rdi_res_buf[idx+1u];
    let c=rdi_res_buf[idx+2u];
    return RdiReservoir(
        b.x,
        (a.y&0x80000000u)!=0u,
        (a.y>>24u)&31u,
        b.y,
        bitcast<f32>(c.x),
        bitcast<f32>(c.y),
    );
}

fn rdi_store_slot(bank:u32, at:u32, half_px:u32, dist:f32, g_norm:vec3<f32>, ph:u32, subpx:u32, r:RdiReservoir) {
    let idx=rdi_res_at(bank,at,half_px);
    if !(dist>0.0) {
        rdi_res_buf[idx]=vec2<u32>(0u,0u);
        rdi_res_buf[idx+1u]=vec2<u32>(RDI_EMPTY,0u);
        rdi_res_buf[idx+2u]=vec2<u32>(0u,0u);
        return;
    }
    let m_clamped=min(r.m,31u);
    let w_clean=select(0.0,min(r.w_out,1e12),r.light_id!=RDI_EMPTY && r.w_out>0.0 && r.p_hat>0.0);
    let mword=rdi_oct16_encode(g_norm)|((ph&255u)<<16u)|(m_clamped<<24u)|((subpx&3u)<<29u)|select(0u,0x80000000u,r.is_emissive);
    rdi_res_buf[idx]=vec2<u32>(bitcast<u32>(dist),mword);
    rdi_res_buf[idx+1u]=vec2<u32>(select(RDI_EMPTY,r.light_id,w_clean>0.0),r.u_packed);
    rdi_res_buf[idx+2u]=vec2<u32>(bitcast<u32>(w_clean),bitcast<u32>(select(0.0,r.p_hat,w_clean>0.0)));
}

// ---- History / filter buffer (16 B/px = vec4<u32>, 3 banks: 0/1 temporal EMA, 2 scratch) ----
struct RdiHist {
    irrad:vec3<f32>,
    hist_n:f32,
    dir:vec3<f32>,
    pen_px:f32,
    emit_frac:f32,
    valid:bool,
    var_luma:f32,
    dir_sharp:f32,
};

fn rdi_hist_at(bank:u32, at:u32, n_px:u32)->u32 {
    return bank*n_px+at;
}

fn rdi_load_hist(bank:u32, at:u32, n_px:u32)->RdiHist {
    let w=rdi_hist_buf[rdi_hist_at(bank,at,n_px)];
    let valid=(w.z&0x80000000u)!=0u;
    if !valid {
        return RdiHist(vec3<f32>(0.0),0.0,vec3<f32>(0.0,1.0,0.0),0.0,0.0,false,0.0,0.0);
    }
    let rg=unpack2x16float(w.x);
    let bn=unpack2x16float(w.y);
    let vs=unpack2x16float(w.w);
    let pen_px=f32((w.z>>16u)&255u)*0.25;
    let emit_frac=f32((w.z>>24u)&127u)*(1.0/127.0);
    return RdiHist(
        vec3<f32>(rg.x,rg.y,bn.x),
        bn.y,
        rdi_oct16_decode(w.z),
        pen_px,
        emit_frac,
        true,
        vs.x,
        vs.y,
    );
}

fn rdi_store_hist(bank:u32, at:u32, n_px:u32, h:RdiHist) {
    let idx=rdi_hist_at(bank,at,n_px);
    if !h.valid {
        rdi_hist_buf[idx]=vec4<u32>(0u);
        return;
    }
    let e=rl_finite(h.irrad);
    let pen_u8=u32(clamp(round(h.pen_px*4.0),0.0,255.0));
    let ef_u7=u32(clamp(round(h.emit_frac*127.0),0.0,127.0));
    let dir_u=rdi_oct16_encode(h.dir);
    rdi_hist_buf[idx]=vec4<u32>(
        pack2x16float(vec2<f32>(e.x,e.y)),
        pack2x16float(vec2<f32>(e.z,clamp(h.hist_n,0.0,64.0))),
        dir_u|(pen_u8<<16u)|(ef_u7<<24u)|0x80000000u,
        pack2x16float(vec2<f32>(clamp(h.var_luma,0.0,65000.0),clamp(h.dir_sharp,0.0,1.0))),
    );
}

// ---- Unified Light Evaluation (Analytical Point/Spot + Emissive Area Triangles) ----
struct RdiEval {
    irrad_exp:vec3<f32>,
    dir:vec3<f32>,
    p_hat:f32,
};

fn rdi_eval_analytical(light_idx:u32, world:vec3<f32>, shading:vec3<f32>)->RdiEval {
    if light_idx>=lighting.count { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let light=lights[light_idx];
    if light.kind.x==0u { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let half_delta=light.position_range.xyz*0.5-world*0.5;
    let scale=max(max(abs(half_delta.x),abs(half_delta.y)),abs(half_delta.z));
    let l=unit_normal(half_delta);
    let nl=max(dot(shading,l),0.0);
    if nl<=0.0 { return RdiEval(vec3<f32>(0.0),l,0.0); }
    let scaled=half_delta/max(scale,1e-30);
    let distance=scale*min(2.0*sqrt(dot(scaled,scaled)),1e37/max(scale,1.0));
    let inv=1.0/max(distance,0.01);
    var atten=inv*inv;
    if light.position_range.w>0.0 {
        let ratio=min(distance/light.position_range.w,1.0);
        let win=max(1.0-ratio*ratio*ratio*ratio,0.0);
        atten*=win*win;
    }
    if light.kind.x==2u {
        let cone=clamp((dot(-l,light.travel_outer.xyz)-light.travel_outer.w)/max(light.rgb_inner.w-light.travel_outer.w,1e-4),0.0,1.0);
        atten*=cone*cone;
    }
    if atten<=0.0 { return RdiEval(vec3<f32>(0.0),l,0.0); }
    let irrad_exp=exposed_product(light.rgb_inner.xyz,vec3<f32>(atten*nl));
    return RdiEval(irrad_exp,l,fg_luminance(irrad_exp));
}

fn rdi_emitter_placement(tri_idx:u32)->u32 {
    let n_emit=gi_word(GI_H_EMITTER_COUNT);
    if tri_idx>=n_emit { return 0xffffffffu; }
    return gi_word(gi_word(GI_H_EMITTERS)+tri_idx*GI_EMITTER_WORDS+13u);
}

fn rdi_eval_emissive(tri_idx:u32, world:vec3<f32>, shading:vec3<f32>)->RdiEval {
    let n_emit=gi_word(GI_H_EMITTER_COUNT);
    if tri_idx>=n_emit { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let r=gi_word(GI_H_EMITTERS)+tri_idx*GI_EMITTER_WORDS;
    let rad=gi_emitter_vec(r+9u);
    if all(rad<=vec3<f32>(0.0)) { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let a=gi_emitter_vec(r);
    let e1=gi_emitter_vec(r+3u);
    let e2=gi_emitter_vec(r+6u);
    let c=a+(e1+e2)*(1.0/3.0);
    let d=c-world;
    let dist2=dot(d,d);
    let ce=cross(e1,e2);
    let area2_sq=dot(ce,ce);
    // Fast exact clamped solid-angle form factor for small/medium emissive triangles
    // (area2 < 0.25 * dist2 -> skips Sutherland-Hodgman clipping + 6 atan2() calls).
    if area2_sq<0.0625*dist2*dist2 && dist2>1e-8 {
        let inv_d=inverseSqrt(dist2);
        let dir=d*inv_d;
        let nl=dot(shading,dir);
        if nl<=0.0 { return RdiEval(vec3<f32>(0.0),shading,0.0); }
        if !fg_emitter_faces(r,a,e1,e2,world) { return RdiEval(vec3<f32>(0.0),shading,0.0); }
        let area2=sqrt(area2_sq);
        let ne=abs(dot(ce,dir))/max(area2,1e-30);
        let area=0.5*area2;
        let omega=(area*ne)/(dist2+area*0.318309886);
        let irrad=omega*nl;
        if irrad<=1e-7 { return RdiEval(vec3<f32>(0.0),shading,0.0); }
        let irrad_exp=exposed_product(rad,vec3<f32>(irrad));
        return RdiEval(irrad_exp,dir,fg_luminance(irrad_exp));
    }
    if !fg_emitter_faces(r,a,e1,e2,world) { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let sh=gi_emitter_sh(world,shading,a,a+e1,a+e2);
    if sh.x<=2.8e-7 { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let f_vec=vec3<f32>(sh.w,sh.y,sh.z)*(1.0/0.488603);
    let irrad=max(dot(f_vec,shading),0.0);
    if irrad<=1e-7 { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    let irrad_exp=exposed_product(rad,vec3<f32>(irrad));
    let dir=select(shading,unit_normal(f_vec),dot(f_vec,f_vec)>1e-12);
    return RdiEval(irrad_exp,dir,fg_luminance(irrad_exp));
}

fn rdi_eval_candidate(light_id:u32, is_emissive:bool, world:vec3<f32>, shading:vec3<f32>)->RdiEval {
    if light_id==RDI_EMPTY { return RdiEval(vec3<f32>(0.0),shading,0.0); }
    if is_emissive { return rdi_eval_emissive(light_id,world,shading); }
    return rdi_eval_analytical(light_id,world,shading);
}

// Visibility ray returning (visibility [0..1], physical penumbra width in world metres or -1).
fn rdi_test_visibility(
    light_id:u32,
    is_emissive:bool,
    u_packed:u32,
    s:RdiSurface,
)->vec2<f32> {
    if light_id==RDI_EMPTY { return vec2<f32>(0.0,-1.0); }
    let uv=unpack2x16unorm(u_packed);
    if !is_emissive {
        if light_id>=lighting.count { return vec2<f32>(0.0,-1.0); }
        let light=lights[light_id];
        if light.kind.w==0u { return vec2<f32>(1.0,-1.0); }
        let l_center=unit_normal(light.position_range.xyz-s.shadow_world);
        var source_pt=light.position_range.xyz;
        let radius=light.source.x;
        if radius>0.0 {
            let disk_n=select(l_center,light.travel_outer.xyz,light.kind.x==2u);
            let axis=select(vec3<f32>(1.0,0.0,0.0),vec3<f32>(0.0,1.0,0.0),abs(disk_n.x)>0.9);
            let tangent=unit_normal(cross(disk_n,axis));
            let bitangent=cross(disk_n,tangent);
            let r=radius*sqrt(uv.x);
            let phi=RDI_TAU*uv.y;
            source_pt+=r*(tangent*cos(phi)+bitangent*sin(phi));
        }
        let origin=fma(s.normal,vec3<f32>(s.epsilon),s.shadow_world);
        let delta=source_pt-origin;
        let dist=length(delta);
        let tmax=dist-max(1e-4*dist,1e-3);
        if !(tmax>s.epsilon) { return vec2<f32>(1.0,-1.0); }
        let t_hit=rl_shadow_hit_t(origin,delta/dist,s.epsilon,tmax);
        let raw_vis=select(0.0,1.0,t_hit<0.0);
        let vis=rdi_local_fade(light.kind.w,raw_vis);
        var pen=-1.0;
        if t_hit>=0.0 {
            pen=select(0.0,radius*t_hit/max(dist-t_hit,0.05),radius>0.0);
        }
        return vec2<f32>(vis,pen);
    }
    let n_emit=gi_word(GI_H_EMITTER_COUNT);
    if light_id>=n_emit { return vec2<f32>(0.0,-1.0); }
    let r=gi_word(GI_H_EMITTERS)+light_id*GI_EMITTER_WORDS;
    let a=gi_emitter_vec(r);
    let e1=gi_emitter_vec(r+3u);
    let e2=gi_emitter_vec(r+6u);
    let u3=fract(uv.x*13.7+uv.y*7.3);
    let cs=fg_sample_clipped_tri(s.world,s.normal,a,e1,e2,vec3<f32>(uv.x,uv.y,u3));
    if cs.area<=1e-10 { return vec2<f32>(0.0,-1.0); }
    let origin=fma(s.normal,vec3<f32>(s.epsilon),s.world);
    let delta=cs.pos-origin;
    let dist=length(delta);
    let tmax=dist-max(2e-3,2e-3*dist);
    if !(tmax>s.epsilon) { return vec2<f32>(1.0,-1.0); }
    let t_hit=rl_shadow_hit_t(origin,delta/dist,s.epsilon,tmax);
    if t_hit<0.0 { return vec2<f32>(1.0,-1.0); }
    let pen=2.0*sqrt(cs.area)*t_hit/max(dist-t_hit,0.05);
    return vec2<f32>(0.0,pen);
}

var<workgroup> rdi_wg_rays:atomic<u32>;

// ============================================================================================
// Pass 1: rdi_sample — Half-res Unified RIS (analytical point/spot + emissive triangles)
//                      with rotating 2x2 full-res sub-pixel + 1 visibility ray + independent
//                      temporal reservoir (rbank -> wbank).
// ============================================================================================
@compute @workgroup_size(8,4) fn rdi_sample(
    @builtin(global_invocation_id) id:vec3<u32>,
    @builtin(local_invocation_index) lane:u32,
) {
    if lane==0u { atomicStore(&rdi_wg_rays,0u); }
    workgroupBarrier();

    let size=textureDimensions(primary_hit);
    let h_size=rdi_half_size(size);
    let in_bounds=all(id.xy<h_size);
    let half_px=h_size.x*h_size.y;
    let h_idx=select(0u,id.y*h_size.x+id.x,in_bounds);
    let wbank=fg_write_bank();
    let rbank=fg_read_bank();
    let frame=fg_frame();

    if in_bounds {
        // Fixed (0,0) grid anchor per 2x2 cell (falling back to k=1..3 only on sky corners)
        // keeps hard direct shadow edges locked to exact pixel centers with zero frame-to-frame
        // sub-pixel oscillation during camera motion.
        let base_px=id.xy*2u;
        var chosen_sub=0u;
        var px=min(base_px,size-vec2<u32>(1u));
        var s=rdi_surface(px,size);
        if s.placement==0u {
            for(var k=1u;k<4u;k+=1u) {
                let cand=min(base_px+vec2<u32>(k&1u,k>>1u),size-vec2<u32>(1u));
                let cs=rdi_surface(cand,size);
                if cs.placement!=0u {
                    s=cs;
                    px=cand;
                    chosen_sub=k;
                    break;
                }
            }
        }
        if s.placement==0u {
            rdi_store_slot(wbank,h_idx,half_px,0.0,vec3<f32>(0.0,1.0,0.0),0u,0u,RdiReservoir(RDI_EMPTY,false,0u,0u,0.0,0.0));
            rdi_store_hist(2u,h_idx,half_px,RdiHist(vec3<f32>(0.0),0.0,vec3<f32>(0.0,1.0,0.0),0.0,0.0,false,0.0,0.0));
        } else {
            let g_norm=rdi_oct16_decode(rdi_oct16_encode(s.normal));
            let ph=rdi_ph8(s.placement);
            let rnd=fg_rand4(id.xy,frame);
            let u_packed=pack2x16unorm(vec2<f32>(rnd.y,rnd.z));

            rdi_prepare_cluster(s.world);
            let n_cluster=rl_light_total();
            let n_emit=select(0u,gi_word(GI_H_EMITTER_COUNT),rdi_has_emitters());

            // Exact-PDF analytical MegaLights mode (n_emit == 0 && 1 <= n_cluster <= 64):
            // deterministic Top-1/Top-2 + IGN residual with zero ReSTIR spatial rays.
            // Emissive meshes (n_emit > 0) and >64-light clusters use 1-SPP ReSTIR DI.
            let exact_ml=n_emit==0u && n_cluster>0u && n_cluster<=64u;
            let relight=rdi_local_lights_changed() || fg_emitter_moved();
            var prev_at=0xffffffffu;
            var prev_world_pt=vec3<f32>(0.0);
            var prev_norm=g_norm;
            var prev=RdiReservoir(RDI_EMPTY,false,0u,0u,0.0,0.0);
            if !exact_ml && fg_state[3]!=0u && !relight && (n_cluster>0u || n_emit>0u) {
                let prev_inv=fg_previous_inv();
                let prev_eye=fg_previous_eye();
                let prev_pa=fg_previous_pixel_angle();
                let prev_wpp=prev_pa*max(length(s.prev_world-prev_eye),0.05);
                let plane_tol=max(5.0*prev_wpp,max(4.0*s.epsilon,0.025));

                if fg_camera_still() && !s.moved {
                    let g=rdi_load_guide(rbank,h_idx,half_px);
                    if g.valid && g.ph==ph && dot(g_norm,g.normal)>=0.90 {
                        let prev_px=rdi_subpx_xy(id.xy,g.subpx,size);
                        let tp=fg_world_from_inv(prev_px,size,g.dist,prev_inv);
                        let dp=tp-s.prev_world;
                        if abs(dot(unit_normal(g_norm+g.normal),dp))<=plane_tol {
                            prev_at=h_idx;
                            prev_world_pt=tp;
                            prev_norm=g.normal;
                        }
                    }
                }
                if prev_at==0xffffffffu {
                    let rp=fg_reproject_pixel(s.prev_world,size);
                    if rp.z>0.0 {
                        let base_h=vec2<i32>(floor((rp.xy-vec2<f32>(0.5))*0.5));
                        var best_err=1e30;
                        for(var k=0u;k<4u;k+=1u) {
                            let qh=base_h+vec2<i32>(i32(k&1u),i32(k>>1u));
                            if any(qh<vec2<i32>(0)) || any(qh>=vec2<i32>(h_size)) { continue; }
                            let q_idx=u32(qh.y)*h_size.x+u32(qh.x);
                            let g=rdi_load_guide(rbank,q_idx,half_px);
                            if !g.valid || g.ph!=ph || dot(g_norm,g.normal)<0.90 { continue; }
                            let prev_px=rdi_subpx_xy(vec2<u32>(qh),g.subpx,size);
                            let tp=fg_world_from_inv(prev_px,size,g.dist,prev_inv);
                            let dp=tp-s.prev_world;
                            let perr=abs(dot(unit_normal(g_norm+g.normal),dp));
                            if perr>plane_tol { continue; }
                            let err=perr+0.1*length(dp);
                            if err<best_err {
                                best_err=err;
                                prev_at=q_idx;
                                prev_world_pt=tp;
                                prev_norm=g.normal;
                            }
                        }
                    }
                }
                if prev_at!=0xffffffffu {
                    prev=rdi_load_res(rbank,prev_at,half_px);
                    if rdi_light_moved(prev.light_id,prev.is_emissive) {
                        prev=RdiReservoir(RDI_EMPTY,false,0u,0u,0.0,0.0);
                        prev_at=0xffffffffu;
                    }
                }
            }
            let is_cut_frame=fg_state[3]==0u;
            let is_cold=is_cut_frame;

            let fp=vec2<f32>(id.xy);
            let ign=fract(52.9829189*fract(dot(fp,vec2<f32>(0.06711056,0.00583715))));
            let f_mod=f32(frame&1023u);
            let u_bn=fract(ign+f_mod*0.6180339887498949);
            let u_area_base=fract(fg_rand4(id.xy,0u).yz+f_mod*vec2<f32>(0.7548776662466927,0.5698402909980532));

            var unsh_irrad=vec3<f32>(0.0);
            var unsh_dir_sum=vec3<f32>(0.0);

            var win_id=RDI_EMPTY;
            var win_emit=false;
            var win_phat=0.0;
            var c1_id=RDI_EMPTY; var c1_emit=false; var c1_phat=0.0;
            var c2_id=RDI_EMPTY; var c2_emit=false; var c2_phat=0.0;
            var c3_id=RDI_EMPTY; var c3_emit=false; var c3_phat=0.0;
            var top0_id=RDI_EMPTY; var top0_phat=0.0;
            var top1_id=RDI_EMPTY; var top1_phat=0.0;
            var any_ml_moved=false;
            var w_sum=0.0;
            var n_sh_cands=0u;
            var u_sel=rnd.x;
            var u_sel1=fract(rnd.x+0.25);
            var u_sel2=fract(rnd.x+0.50);
            var u_sel3=fract(rnd.x+0.75);

            // 1) Analytical local lights (exact scan up to 64 lights/cluster; stratified 32 beyond 64).
            if n_cluster>0u {
                if n_cluster<=64u {
                    for(var i=0u;i<n_cluster;i+=1u) {
                        let idx=rl_light_index(i);
                        if idx>=lighting.count { continue; }
                        let light=lights[idx];
                        if light.kind.x==0u { continue; }
                        let ev=rdi_eval_analytical(idx,s.world,s.shading);
                        if ev.p_hat<=0.0 { continue; }
                        if exact_ml && rdi_light_moved(idx,false) { any_ml_moved=true; }
                        if light.kind.w==0u {
                            unsh_irrad+=ev.irrad_exp;
                            unsh_dir_sum+=ev.dir*ev.p_hat;
                            continue;
                        }
                        n_sh_cands+=1u;
                        w_sum+=ev.p_hat;
                        if exact_ml {
                            if ev.p_hat>top0_phat {
                                top1_id=top0_id; top1_phat=top0_phat;
                                top0_id=idx; top0_phat=ev.p_hat;
                            } else if ev.p_hat>top1_phat {
                                top1_id=idx; top1_phat=ev.p_hat;
                            }
                        } else {
                            let prob=ev.p_hat/max(w_sum,1e-30);
                            if u_sel<prob {
                                win_id=idx; win_emit=false; win_phat=ev.p_hat;
                                u_sel=u_sel/max(prob,1e-7);
                            } else {
                                u_sel=(u_sel-prob)/max(1.0-prob,1e-7);
                            }
                            if is_cold {
                                if u_sel1<prob { c1_id=idx; c1_emit=false; c1_phat=ev.p_hat; u_sel1=u_sel1/max(prob,1e-7); }
                                else { u_sel1=(u_sel1-prob)/max(1.0-prob,1e-7); }
                                if u_sel2<prob { c2_id=idx; c2_emit=false; c2_phat=ev.p_hat; u_sel2=u_sel2/max(prob,1e-7); }
                                else { u_sel2=(u_sel2-prob)/max(1.0-prob,1e-7); }
                                if u_sel3<prob { c3_id=idx; c3_emit=false; c3_phat=ev.p_hat; u_sel3=u_sel3/max(prob,1e-7); }
                                else { u_sel3=(u_sel3-prob)/max(1.0-prob,1e-7); }
                            }
                        }
                    }
                } else {
                    let m_loc=32u;
                    let inv_p=f32(n_cluster)/f32(m_loc);
                    let h0=fg_hash(h_idx^(frame*0x9e3779b1u)^0x13579bdfu);
                    for(var k=0u;k<m_loc;k+=1u) {
                        let hk=fg_hash(h0^(k*0x85ebca6bu));
                        let ci=min(u32(fract((f32(k)+f32(hk&0xffffu)*(1.0/65536.0))/f32(m_loc))*f32(n_cluster)),n_cluster-1u);
                        let idx=rl_light_index(ci);
                        if idx>=lighting.count { continue; }
                        let light=lights[idx];
                        if light.kind.x==0u { continue; }
                        let ev=rdi_eval_analytical(idx,s.world,s.shading);
                        if ev.p_hat<=0.0 { continue; }
                        n_sh_cands+=1u;
                        let wk=ev.p_hat*inv_p;
                        w_sum+=wk;
                        let prob=wk/max(w_sum,1e-30);
                        if u_sel<prob {
                            win_id=idx; win_emit=false; win_phat=ev.p_hat;
                            u_sel=u_sel/max(prob,1e-7);
                        } else {
                            u_sel=(u_sel-prob)/max(1.0-prob,1e-7);
                        }
                        if is_cold {
                            if u_sel1<prob { c1_id=idx; c1_emit=false; c1_phat=ev.p_hat; u_sel1=u_sel1/max(prob,1e-7); }
                            else { u_sel1=(u_sel1-prob)/max(1.0-prob,1e-7); }
                            if u_sel2<prob { c2_id=idx; c2_emit=false; c2_phat=ev.p_hat; u_sel2=u_sel2/max(prob,1e-7); }
                            else { u_sel2=(u_sel2-prob)/max(1.0-prob,1e-7); }
                            if u_sel3<prob { c3_id=idx; c3_emit=false; c3_phat=ev.p_hat; u_sel3=u_sel3/max(prob,1e-7); }
                            else { u_sel3=(u_sel3-prob)/max(1.0-prob,1e-7); }
                        }
                    }
                }
            }

            // 2) Emissive area triangles (1..100,000+ via exact scan <= 8 or power CDF > 8).
            if n_emit>0u {
                if n_emit<=8u {
                    for(var e=0u;e<n_emit;e+=1u) {
                        let ev=rdi_eval_emissive(e,s.world,s.shading);
                        if ev.p_hat<=0.0 { continue; }
                        n_sh_cands+=1u;
                        w_sum+=ev.p_hat;
                        let prob=ev.p_hat/max(w_sum,1e-30);
                        if u_sel<prob {
                            win_id=e; win_emit=true; win_phat=ev.p_hat;
                            u_sel=u_sel/max(prob,1e-7);
                        } else {
                            u_sel=(u_sel-prob)/max(1.0-prob,1e-7);
                        }
                        if is_cold {
                            if u_sel1<prob { c1_id=e; c1_emit=true; c1_phat=ev.p_hat; u_sel1=u_sel1/max(prob,1e-7); }
                            else { u_sel1=(u_sel1-prob)/max(1.0-prob,1e-7); }
                            if u_sel2<prob { c2_id=e; c2_emit=true; c2_phat=ev.p_hat; u_sel2=u_sel2/max(prob,1e-7); }
                            else { u_sel2=(u_sel2-prob)/max(1.0-prob,1e-7); }
                            if u_sel3<prob { c3_id=e; c3_emit=true; c3_phat=ev.p_hat; u_sel3=u_sel3/max(prob,1e-7); }
                            else { u_sel3=(u_sel3-prob)/max(1.0-prob,1e-7); }
                        }
                    }
                } else {
                    let m_em=select(4u,8u,is_cut_frame);
                    let h0=fg_hash(h_idx^(frame*0x27d4eb2fu)^0x517cc1b7u);
                    for(var k=0u;k<m_em;k+=1u) {
                        let hk=fg_hash(h0^(k*0xc2b2ae35u));
                        let uk=fract((f32(k)+f32(hk&0xffffu)*(1.0/65536.0))/f32(m_em));
                        let pick=gi_emitter_pick(uk);
                        if pick.probability<=0.0 { continue; }
                        let ev=rdi_eval_emissive(pick.index,s.world,s.shading);
                        if ev.p_hat<=0.0 { continue; }
                        n_sh_cands+=1u;
                        let wk=ev.p_hat/max(f32(m_em)*pick.probability,1e-30);
                        w_sum+=wk;
                        let prob=wk/max(w_sum,1e-30);
                        if u_sel<prob {
                            win_id=pick.index; win_emit=true; win_phat=ev.p_hat;
                            u_sel=u_sel/max(prob,1e-7);
                        } else {
                            u_sel=(u_sel-prob)/max(1.0-prob,1e-7);
                        }
                        if is_cold {
                            if u_sel1<prob { c1_id=pick.index; c1_emit=true; c1_phat=ev.p_hat; u_sel1=u_sel1/max(prob,1e-7); }
                            else { u_sel1=(u_sel1-prob)/max(1.0-prob,1e-7); }
                            if u_sel2<prob { c2_id=pick.index; c2_emit=true; c2_phat=ev.p_hat; u_sel2=u_sel2/max(prob,1e-7); }
                            else { u_sel2=(u_sel2-prob)/max(1.0-prob,1e-7); }
                            if u_sel3<prob { c3_id=pick.index; c3_emit=true; c3_phat=ev.p_hat; u_sel3=u_sel3/max(prob,1e-7); }
                            else { u_sel3=(u_sel3-prob)/max(1.0-prob,1e-7); }
                        }
                    }
                }
            }

            var cur=RdiReservoir(win_id,win_emit,1u,u_packed,select(0.0,w_sum/max(win_phat,1e-30),win_id!=RDI_EMPTY && win_phat>0.0),win_phat);
            var pen_world=-1.0;
            var det_rgb=vec3<f32>(0.0);
            var rem_rgb=vec3<f32>(0.0);
            var direct_dir=vec3<f32>(0.0);
            var has_cold_rgb=false;

            // Exact-PDF analytical MegaLights pass 2: trace Top-1 deterministically everywhere,
            // plus Top-2 deterministically whenever a 2nd light is significant (>= 20% of w_sum)
            // or on frame 0/cut (exact double shadows + multi-color walls, only 2 rays steady on
            // single-dominant areas!), plus 1 steady / 2 cut-frame IGN+Golden-Ratio residual rays.
            let use_top1=exact_ml && top1_id!=RDI_EMPTY && (is_cut_frame || top1_phat>=0.20*w_sum);
            let eff_top1_id=select(RDI_EMPTY,top1_id,use_top1);
            let eff_top1_phat=select(0.0,top1_phat,use_top1);
            let n_det=select(1u,2u,eff_top1_id!=RDI_EMPTY);
            let w_rem=select(0.0,max(w_sum-top0_phat-eff_top1_phat,0.0),exact_ml);
            let n_rem_rays=select(0u,select(1u,2u,is_cut_frame && n_sh_cands>=4u),exact_ml && n_sh_cands>n_det && w_rem>1e-30);
            var rem0_id=RDI_EMPTY; var rem0_phat=0.0;
            var rem1_id=RDI_EMPTY; var rem1_phat=0.0;
            if n_rem_rays>0u && w_sum>=RDI_MIN_VIS_LUM {
                let inv_nr=1.0/f32(n_rem_rays);
                let t0=(u_bn*inv_nr)*w_rem;
                let t1=((u_bn+1.0)*inv_nr)*w_rem;
                var cdf=0.0;
                var last_id=RDI_EMPTY; var last_phat=0.0;
                for(var i=0u;i<n_cluster;i+=1u) {
                    let idx=rl_light_index(i);
                    if idx>=lighting.count || idx==top0_id || idx==eff_top1_id { continue; }
                    let light=lights[idx];
                    if light.kind.x==0u || light.kind.w==0u { continue; }
                    let ev=rdi_eval_analytical(idx,s.world,s.shading);
                    if ev.p_hat<=0.0 { continue; }
                    cdf+=ev.p_hat;
                    last_id=idx; last_phat=ev.p_hat;
                    if rem0_id==RDI_EMPTY && cdf>=t0 { rem0_id=idx; rem0_phat=ev.p_hat; }
                    if n_rem_rays==2u && rem1_id==RDI_EMPTY && cdf>=t1 { rem1_id=idx; rem1_phat=ev.p_hat; }
                    if rem0_id!=RDI_EMPTY && (n_rem_rays<2u || rem1_id!=RDI_EMPTY) { break; }
                }
                if rem0_id==RDI_EMPTY { rem0_id=last_id; rem0_phat=last_phat; }
                if n_rem_rays==2u && rem1_id==RDI_EMPTY { rem1_id=last_id; rem1_phat=last_phat; }
            }

            // Single unified visibility loop (ONE rdi_test_visibility call site -> zero BVH
            // register spill on Non-RT):
            // - exact_ml: adaptive Top-1/Top-2 deterministic + 1 steady / 2 cut-frame residual.
            // - ReSTIR DI (emit_active || n_cluster > 64): 1 steady ray, 4 stratified on cut/wide.
            // - Sub-LSB pixels (w_sum < RDI_MIN_VIS_LUM): 0 rays traced.
            let do_exact_trace=exact_ml && top0_id!=RDI_EMPTY && w_sum>=RDI_MIN_VIS_LUM;
            let do_ris_trace=!exact_ml && cur.light_id!=RDI_EMPTY && cur.w_out>0.0 && w_sum>=RDI_MIN_VIS_LUM;
            if do_exact_trace || do_ris_trace {
                let needs_ray=do_exact_trace || cur.is_emissive || (cur.light_id<lighting.count && lights[cur.light_id].kind.w!=0u);
                let is_area=!do_exact_trace && (cur.is_emissive || (cur.light_id<lighting.count && lights[cur.light_id].source.x>0.0));
                let stratify_cold=!do_exact_trace && is_cold && needs_ray && (is_cut_frame || (rdi_is_wide() && is_area)) && (n_sh_cands>1u || is_area);
                let n_rays=select(
                    select(1u,select(2u,4u,is_cut_frame || prev.m==0u),stratify_cold),
                    n_det+n_rem_rays,
                    do_exact_trace,
                );
                if needs_ray { atomicAdd(&rdi_wg_rays,n_rays); }
                let offs=array<vec2<f32>,4>(
                    vec2<f32>(0.0,0.0),
                    vec2<f32>(0.5,0.5),
                    vec2<f32>(0.25,0.75),
                    vec2<f32>(0.75,0.25),
                );
                let exact_ids=select(
                    vec4<u32>(top0_id,rem0_id,rem1_id,RDI_EMPTY),
                    vec4<u32>(top0_id,eff_top1_id,rem0_id,rem1_id),
                    n_det==2u,
                );
                let exact_phats=select(
                    vec4<f32>(top0_phat,rem0_phat,rem1_phat,0.0),
                    vec4<f32>(top0_phat,eff_top1_phat,rem0_phat,rem1_phat),
                    n_det==2u,
                );
                let ids=select(
                    vec4<u32>(win_id,c1_id,c2_id,c3_id),
                    exact_ids,
                    do_exact_trace,
                );
                let emits=select(
                    vec4<u32>(u32(win_emit),u32(c1_emit),u32(c2_emit),u32(c3_emit)),
                    vec4<u32>(0u),
                    do_exact_trace,
                );
                let phats=select(
                    vec4<f32>(win_phat,c1_phat,c2_phat,c3_phat),
                    exact_phats,
                    do_exact_trace,
                );
                let area_uv=select(vec2<f32>(rnd.y,rnd.z),u_area_base,do_exact_trace);
                var v_sum=0.0;
                var u_pick=rnd.w;
                var best_id=RDI_EMPTY; var best_emit=false; var best_phat=0.0; var best_u=u_packed;
                var prev_vp=vec2<f32>(0.0,-1.0);
                has_cold_rgb=!do_exact_trace && is_cut_frame && stratify_cold;
                let rem_scale=select(0.0,w_rem/f32(max(n_rem_rays,1u)),n_rem_rays>0u);
                for(var kk=0u;kk<n_rays;kk+=1u) {
                    let kid=ids[kk];
                    if kid==RDI_EMPTY { continue; }
                    let kemit=emits[kk]!=0u;
                    let kphat=phats[kk];
                    let ku=pack2x16unorm(fract(area_uv+offs[kk]));
                    let dup_pt=do_exact_trace && kk==n_det+1u && kid==rem0_id && kid<lighting.count && lights[kid].source.x==0.0;
                    let vp=select(rdi_test_visibility(kid,kemit,ku,s),prev_vp,dup_pt);
                    prev_vp=vp;
                    if vp.y>=0.0 { pen_world=select(min(pen_world,vp.y),vp.y,pen_world<0.0); }
                    if vp.x>0.0 {
                        if do_exact_trace {
                            let evk=rdi_eval_analytical(kid,s.world,s.shading);
                            if kk<n_det {
                                det_rgb+=evk.irrad_exp*vp.x;
                                direct_dir+=evk.dir*(evk.p_hat*vp.x);
                            } else if kphat>1e-30 {
                                let rw=(rem_scale/kphat)*vp.x;
                                rem_rgb+=evk.irrad_exp*rw;
                                direct_dir+=evk.dir*(evk.p_hat*rw);
                            }
                        } else {
                            v_sum+=vp.x;
                            if has_cold_rgb && kphat>1e-30 {
                                let evk=rdi_eval_candidate(kid,kemit,s.world,s.shading);
                                det_rgb+=(evk.irrad_exp/kphat)*vp.x;
                                direct_dir+=evk.dir*vp.x;
                            }
                            let p=vp.x/max(v_sum,1e-30);
                            if u_pick<p {
                                best_id=kid; best_emit=kemit; best_phat=kphat; best_u=ku;
                                u_pick=u_pick/max(p,1e-7);
                            } else {
                                u_pick=(u_pick-p)/max(1.0-p,1e-7);
                            }
                        }
                    }
                }
                if !do_exact_trace {
                    let vis_avg=v_sum/f32(n_rays);
                    let out_m=select(1u,n_rays,is_cut_frame);
                    if has_cold_rgb {
                        det_rgb=rl_finite(det_rgb*(w_sum/f32(n_rays)));
                    }
                    if vis_avg<=0.0 || best_id==RDI_EMPTY || best_phat<=0.0 {
                        cur=RdiReservoir(RDI_EMPTY,false,out_m,u_packed,0.0,0.0);
                    } else {
                        cur=RdiReservoir(best_id,best_emit,out_m,best_u,(w_sum*vis_avg)/max(best_phat,1e-30),best_phat);
                    }
                }
            }

            // Independent temporal reservoir merge from rbank (ReSTIR DI path only).
            var res=cur;
            var picked_prev=false;
            if !exact_ml && prev_at!=0xffffffffu && prev.m>0u {
                let er=rdi_exp_ratio();
                prev.p_hat*=er;
                let ev_prev_cur=rdi_eval_candidate(prev.light_id,prev.is_emissive,s.world,s.shading);
                let p_prev_cur=ev_prev_cur.p_hat;
                // Gentle per-light intensity flicker adapts smoothly via lower M cap without
                // nuking reservoirs across static lights or falsely triggering on curved motion.
                let intensity_drifted=rdi_local_intensity_changed()
                    && abs(p_prev_cur-prev.p_hat)>0.08*max(p_prev_cur,prev.p_hat);
                let m_cap=select(select(RDI_M_MAX,5u,s.moved),4u,intensity_drifted);
                prev.m=min(prev.m,m_cap);

                let m_cur=f32(cur.m);
                let m_prev=f32(prev.m);
                let p_cur_prev=rdi_eval_candidate(cur.light_id,cur.is_emissive,prev_world_pt,prev_norm).p_hat;

                var w_prev=0.0;
                if prev.light_id!=RDI_EMPTY && prev.w_out>0.0 && p_prev_cur>0.0 && prev.p_hat>0.0 {
                    let denom=m_prev*prev.p_hat+m_cur*p_prev_cur;
                    let mis_prev=select(0.0,(m_prev*prev.p_hat)/denom,denom>1e-30);
                    w_prev=mis_prev*p_prev_cur*prev.w_out;
                }
                var mis_cur=1.0;
                if cur.light_id!=RDI_EMPTY && cur.p_hat>0.0 {
                    let denom=m_cur*cur.p_hat+m_prev*p_cur_prev;
                    mis_cur=select(1.0,(m_cur*cur.p_hat)/denom,denom>1e-30);
                }
                let w_cur=select(0.0,mis_cur*cur.p_hat*cur.w_out,cur.light_id!=RDI_EMPTY && cur.w_out>0.0);
                let w_tot=w_cur+w_prev;
                if w_prev>0.0 && (w_cur<=0.0 || rnd.w*w_tot<w_prev) {
                    res=prev;
                    res.p_hat=p_prev_cur;
                    picked_prev=true;
                } else {
                    res=cur;
                }
                res.m=min(cur.m+prev.m,m_cap+1u);
                res.w_out=select(0.0,w_tot/max(res.p_hat,1e-30),res.light_id!=RDI_EMPTY && res.p_hat>0.0 && w_tot>0.0);
                if res.w_out<=0.0 { res.light_id=RDI_EMPTY; }
            }

            // Invalidate stale temporal shadow reservoirs ONLY when a receiver, light, or dynamic
            // blocker actually moved (spatially interleaved 1/4 phase avoids block stripes).
            let check_prev_vis=s.moved
                || rdi_light_moved(res.light_id,res.is_emissive)
                || (fg_recently_changed() && (((id.x+id.y*3u+frame)&3u)==0u));
            if !exact_ml && picked_prev && res.light_id!=RDI_EMPTY && res.w_out>0.0 && check_prev_vis {
                let needs_ray=res.is_emissive || (res.light_id<lighting.count && lights[res.light_id].kind.w!=0u);
                if needs_ray { atomicAdd(&rdi_wg_rays,1u); }
                let vp=rdi_test_visibility(res.light_id,res.is_emissive,res.u_packed,s);
                if vp.y>=0.0 { pen_world=vp.y; }
                if vp.x<=0.0 {
                    res.light_id=RDI_EMPTY;
                    res.w_out=0.0;
                    res.m=1u;
                }
            }

            if exact_ml {
                res=RdiReservoir(RDI_EMPTY,false,0u,0u,0.0,0.0);
            } else if cur.w_out>0.0 && w_sum<RDI_MIN_VIS_LUM && !picked_prev {
                res=RdiReservoir(RDI_EMPTY,false,1u,u_packed,0.0,0.0);
            }
            rdi_store_slot(wbank,h_idx,half_px,s.dist,g_norm,ph,chosen_sub,res);
            let direct_tot=rl_finite(det_rgb+rem_rgb);
            let has_direct_scr=exact_ml || has_cold_rgb;
            let scr_irrad=select(unsh_irrad,rl_finite(unsh_irrad+direct_tot),has_direct_scr);
            let scr_dir_vec=select(unsh_dir_sum,unsh_dir_sum+direct_dir,has_direct_scr);
            let scr_dir_len=length(scr_dir_vec);
            let unsh_dir=select(s.shading,scr_dir_vec/scr_dir_len,scr_dir_len>1e-7);
            let scr_sharp=select(0.0,clamp(scr_dir_len/max(fg_luminance(scr_irrad),1e-7),0.0,1.0),fg_luminance(scr_irrad)>1e-7);
            let scr_mode=select(select(0.0,0.25,has_cold_rgb),select(0.60,1.00,any_ml_moved),exact_ml);
            let scr_rem_l=select(0.0,fg_luminance(rl_finite(rem_rgb)),exact_ml);
            let ray=primary_ray(px,size);
            let pa=length(ray.dx_far-ray.dx_near)/max(length(ray.far-ray.near),1e-30);
            let wpp_h=2.0*pa*max(s.dist,0.05);
            let pen_px=select(0.0,clamp(pen_world/max(wpp_h,1e-5),0.0,63.0),pen_world>=0.0);
            rdi_store_hist(2u,h_idx,half_px,RdiHist(scr_irrad,select(0.0,1.0,pen_world>=0.0),unsh_dir,pen_px,scr_mode,true,scr_rem_l,scr_sharp));
        }
    }
    workgroupBarrier();
    if lane==0u {
        let r=atomicLoad(&rdi_wg_rays);
        if r>0u { atomicAdd(&fg_requests[2u],r); }
    }
}

// ============================================================================================
// Pass 2: rdi_spatial — Half-res exact Wyman 2021 Pairwise MIS (zero-matmul sub-pixel rays)
//                       + <=1 visibility ray + non-feedback variance-clipped temporal EMA
// ============================================================================================
@compute @workgroup_size(8,4) fn rdi_spatial(
    @builtin(global_invocation_id) id:vec3<u32>,
    @builtin(local_invocation_index) lane:u32,
) {
    if lane==0u { atomicStore(&rdi_wg_rays,0u); }
    workgroupBarrier();

    let size=textureDimensions(primary_hit);
    let h_size=rdi_half_size(size);
    let in_bounds=all(id.xy<h_size);
    let half_px=h_size.x*h_size.y;
    let h_idx=select(0u,id.y*h_size.x+id.x,in_bounds);
    let wbank=fg_write_bank();
    let rbank=fg_read_bank();
    let frame=fg_frame();

    if in_bounds {
        let g_c=rdi_load_guide(wbank,h_idx,half_px);
        if !g_c.valid {
            rdi_store_hist(wbank,h_idx,half_px,RdiHist(vec3<f32>(0.0),0.0,vec3<f32>(0.0,1.0,0.0),0.0,0.0,false,0.0,0.0));
        } else {
            let scratch=rdi_load_hist(2u,h_idx,half_px);
            let use_direct_ml=scratch.emit_frac>0.45;
            let ml_moved=scratch.emit_frac>0.85;
            let use_cold_multi=!use_direct_ml && fg_state[3]==0u && scratch.emit_frac>0.15;

            // Zero-matmul linear-ray world reconstruction for center & half-res neighbors.
            let px=rdi_subpx_xy(id.xy,g_c.subpx,size);
            let ray=primary_ray(px,size);
            let dir_base=ray.far-ray.near;
            let inv_dir_len=inverseSqrt(max(dot(dir_base,dir_base),1e-30));
            let dx_dir=ray.dx_far-ray.dx_near;
            let dy_dir=ray.dy_far-ray.dy_near;
            let p_c_fast=fma(dir_base*inv_dir_len,vec3<f32>(g_c.dist),ray.near);
            let pa=length(dx_dir)*inv_dir_len;
            let wpp_h=2.0*pa*max(g_c.dist,0.05);
            let plane_tol=max(2.5*wpp_h,0.015);

            var has_surf=false;
            var s:RdiSurface;
            var eval_world=p_c_fast;
            var eval_shading=g_c.normal;
            var nbr_l1=0.0;
            var nbr_l2=0.0;
            var nbr_n=0.0;
            var rem_l1=0.0;
            var rem_l2=0.0;
            var pen_px=scratch.pen_px;
            var has_pen=scratch.hist_n>0.5;
            var tot_irrad=vec3<f32>(0.0);
            var tot_l=0.0;
            var emit_frac=0.0;
            var dom_dir=g_c.normal;
            var dir_sharp=0.0;
            var relight=rdi_local_lights_changed() || fg_emitter_moved();

            if use_direct_ml {
                if !fg_camera_still() || fg_recently_changed() {
                    s=rdi_surface(px,size);
                    if s.placement!=0u {
                        has_surf=true;
                        eval_world=s.world;
                        eval_shading=s.shading;
                    }
                }
                for(var dy=-1;dy<=1;dy+=1) {
                    for(var dx=-1;dx<=1;dx+=1) {
                        if dx==0 && dy==0 { continue; }
                        let q=vec2<i32>(id.xy)+vec2<i32>(dx,dy);
                        if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) { continue; }
                        let q_idx=u32(q.y)*h_size.x+u32(q.x);
                        let g_q=rdi_load_guide(wbank,q_idx,half_px);
                        if !g_q.valid || g_q.ph!=g_c.ph || dot(g_c.normal,g_q.normal)<0.94 { continue; }
                        let q_px=rdi_subpx_xy(vec2<u32>(q),g_q.subpx,size);
                        let off_px=vec2<f32>(vec2<i32>(q_px)-vec2<i32>(px));
                        let q_near=fma(ray.dx_near,vec3<f32>(off_px.x),fma(ray.dy_near,vec3<f32>(off_px.y),ray.near));
                        let q_dir=normalize(fma(dx_dir,vec3<f32>(off_px.x),fma(dy_dir,vec3<f32>(off_px.y),dir_base)));
                        let q_world=fma(q_dir,vec3<f32>(g_q.dist),q_near);
                        let dp=q_world-eval_world;
                        if max(abs(dot(g_c.normal,dp)),abs(dot(g_q.normal,dp)))>plane_tol { continue; }
                        let q_scr=rdi_load_hist(2u,q_idx,half_px);
                        if !q_scr.valid { continue; }
                        if q_scr.hist_n>0.5 {
                            pen_px=max(pen_px,q_scr.pen_px);
                            has_pen=true;
                        }
                        let q_l=fg_luminance(q_scr.irrad);
                        let q_r=q_scr.var_luma;
                        nbr_l1+=q_l;
                        nbr_l2+=q_l*q_l;
                        rem_l1+=q_r;
                        rem_l2+=q_r*q_r;
                        nbr_n+=1.0;
                    }
                }
                relight=relight || ml_moved;
                tot_irrad=scratch.irrad;
                tot_l=fg_luminance(tot_irrad);
                let rem_l=scratch.var_luma;
                if !relight && nbr_n>=2.0 && rem_l>0.25*tot_l && tot_l>1e-5 {
                    let mean_n=nbr_l1/nbr_n;
                    let sig_n=sqrt(max(nbr_l2/nbr_n-mean_n*mean_n,0.0));
                    let cap=max(3.5*mean_n,mean_n+3.0*sig_n)+0.05;
                    if tot_l>cap {
                        tot_irrad*=cap/tot_l;
                        tot_l=cap;
                    }
                }
                dom_dir=scratch.dir;
                dir_sharp=scratch.dir_sharp;
                emit_frac=0.0;
            } else {
                let r_c=rdi_load_res(wbank,h_idx,half_px);
                let rnd=fg_rand4(id.xy+vec2<u32>(53u,97u),frame);
                let k_cnt=select(3u,4u,r_c.m<4u);
                let k_f=f32(k_cnt);
                let radius=select(2.0,3.0,r_c.m<4u);
                let a0=rnd.x*RDI_TAU;

                let m_c=f32(max(r_c.m,1u));
                var c_mis_sum=0.0;
                var w_sum=0.0;
                var win=RdiReservoir(RDI_EMPTY,false,0u,0u,0.0,0.0);
                var win_from_nbr=false;
                var u_sel=rnd.y;

                if !fg_camera_still() || fg_recently_changed() {
                    s=rdi_surface(px,size);
                    if s.placement!=0u {
                        has_surf=true;
                        eval_world=s.world;
                        eval_shading=s.shading;
                    }
                }

                for(var k=0u;k<k_cnt;k+=1u) {
                    let ang=a0+f32(k)*(RDI_TAU/k_f);
                    let rad=radius*sqrt((f32(k)+0.5)/k_f);
                    let off=vec2<i32>(round(vec2<f32>(cos(ang),sin(ang))*rad));
                    let q=vec2<i32>(id.xy)+off;
                    if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {
                        c_mis_sum+=1.0;
                        continue;
                    }
                    let q_idx=u32(q.y)*h_size.x+u32(q.x);
                    let g_q=rdi_load_guide(wbank,q_idx,half_px);
                    if !g_q.valid || g_q.ph!=g_c.ph || dot(g_c.normal,g_q.normal)<0.94 {
                        c_mis_sum+=1.0;
                        continue;
                    }
                    let q_px=rdi_subpx_xy(vec2<u32>(q),g_q.subpx,size);
                    let off_px=vec2<f32>(vec2<i32>(q_px)-vec2<i32>(px));
                    let q_near=fma(ray.dx_near,vec3<f32>(off_px.x),fma(ray.dy_near,vec3<f32>(off_px.y),ray.near));
                    let q_dir=normalize(fma(dx_dir,vec3<f32>(off_px.x),fma(dy_dir,vec3<f32>(off_px.y),dir_base)));
                    let q_world=fma(q_dir,vec3<f32>(g_q.dist),q_near);
                    let dp=q_world-eval_world;
                    if max(abs(dot(g_c.normal,dp)),abs(dot(g_q.normal,dp)))>plane_tol {
                        c_mis_sum+=1.0;
                        continue;
                    }
                    let r_q=rdi_load_res(wbank,q_idx,half_px);
                    if r_q.m==0u {
                        c_mis_sum+=1.0;
                        continue;
                    }

                    let q_scr=rdi_load_hist(2u,q_idx,half_px);
                    if q_scr.valid && q_scr.hist_n>0.5 {
                        pen_px=max(pen_px,q_scr.pen_px);
                        has_pen=true;
                    }
                    let q_est=select(0.0,r_q.p_hat*r_q.w_out,r_q.light_id!=RDI_EMPTY && r_q.w_out>0.0)+fg_luminance(q_scr.irrad);
                    nbr_l1+=q_est;
                    nbr_l2+=q_est*q_est;
                    nbr_n+=1.0;

                    if r_c.light_id==RDI_EMPTY && r_q.light_id==RDI_EMPTY {
                        c_mis_sum+=1.0;
                        continue;
                    }

                    let m_q=f32(r_q.m);
                    if r_c.light_id!=RDI_EMPTY && r_c.p_hat>0.0 {
                        let p_c_at_q=rdi_eval_candidate(r_c.light_id,r_c.is_emissive,q_world,g_q.normal).p_hat;
                        let denom_c=m_c*r_c.p_hat+k_f*m_q*p_c_at_q;
                        c_mis_sum+=select(1.0,(m_c*r_c.p_hat)/denom_c,denom_c>1e-30);
                    } else {
                        c_mis_sum+=1.0;
                    }

                    if r_q.light_id!=RDI_EMPTY && r_q.w_out>0.0 && r_q.p_hat>0.0 {
                        let p_q_at_c=rdi_eval_candidate(r_q.light_id,r_q.is_emissive,eval_world,eval_shading).p_hat;
                        if p_q_at_c>0.0 {
                            let denom_q=m_c*p_q_at_c+k_f*m_q*r_q.p_hat;
                            let mis_q=select(0.0,(m_q*r_q.p_hat)/denom_q,denom_q>1e-30);
                            let w_q=mis_q*p_q_at_c*r_q.w_out;
                            if w_q>0.0 {
                                w_sum+=w_q;
                                let prob=w_q/max(w_sum,1e-30);
                                if u_sel<prob {
                                    win=r_q;
                                    win.p_hat=p_q_at_c;
                                    win_from_nbr=true;
                                    u_sel=u_sel/max(prob,1e-7);
                                } else {
                                    u_sel=(u_sel-prob)/max(1.0-prob,1e-7);
                                }
                            }
                        }
                    }
                }

                let m_c_mis=c_mis_sum/k_f;
                if r_c.light_id!=RDI_EMPTY && r_c.w_out>0.0 && r_c.p_hat>0.0 {
                    let w_c=m_c_mis*r_c.p_hat*r_c.w_out;
                    if w_c>0.0 {
                        w_sum+=w_c;
                        let prob=w_c/max(w_sum,1e-30);
                        if u_sel<prob {
                            win=r_c;
                            win_from_nbr=false;
                        }
                    }
                }

                win.w_out=select(0.0,w_sum/max(win.p_hat,1e-30),win.light_id!=RDI_EMPTY && win.p_hat>0.0 && w_sum>0.0);

                if win_from_nbr && win.light_id!=RDI_EMPTY && win.w_out>0.0 && w_sum>=RDI_MIN_VIS_LUM {
                    let same_emit_place=win.is_emissive && r_c.is_emissive && r_c.w_out>0.0
                        && rdi_emitter_placement(win.light_id)==rdi_emitter_placement(r_c.light_id);
                    let same_lit=(win.light_id==r_c.light_id && win.is_emissive==r_c.is_emissive
                        && r_c.w_out>0.0 && (!has_pen || (!win.is_emissive && win.light_id<lighting.count && lights[win.light_id].source.x==0.0)))
                        || (same_emit_place && !has_pen);
                    if !same_lit {
                        if !has_surf {
                            s=rdi_surface(px,size);
                            has_surf=s.placement!=0u;
                        }
                        if has_surf {
                            let needs_ray=win.is_emissive || (win.light_id<lighting.count && lights[win.light_id].kind.w!=0u);
                            if needs_ray { atomicAdd(&rdi_wg_rays,1u); }
                            let vp=rdi_test_visibility(win.light_id,win.is_emissive,win.u_packed,s);
                            if vp.y>=0.0 {
                                pen_px=max(pen_px,clamp(vp.y/max(wpp_h,1e-5),0.5,63.0));
                                has_pen=true;
                            }
                            if vp.x<=0.0 {
                                win.light_id=RDI_EMPTY;
                                win.w_out=0.0;
                            } else {
                                win.w_out*=vp.x;
                            }
                        }
                    }
                }

                var win_irrad=vec3<f32>(0.0);
                var win_dir=eval_shading;
                var win_emit=false;
                if win.light_id!=RDI_EMPTY && win.w_out>0.0 {
                    let ev=rdi_eval_candidate(win.light_id,win.is_emissive,eval_world,eval_shading);
                    win_irrad=rl_finite(ev.irrad_exp*win.w_out);
                    win_dir=ev.dir;
                    win_emit=win.is_emissive;
                }

                let light_moved=rdi_light_moved(win.light_id,win.is_emissive);
                relight=relight || light_moved;
                if !relight && nbr_n>=2.0 {
                    let mean_n=nbr_l1/nbr_n;
                    let sig_n=sqrt(max(nbr_l2/nbr_n-mean_n*mean_n,0.0));
                    let cap=max(6.0*mean_n,mean_n+4.5*sig_n+0.12);
                    let wl=fg_luminance(win_irrad);
                    if wl>cap && wl>1e-5 {
                        win_irrad*=cap/wl;
                    }
                }

                tot_irrad=select(rl_finite(win_irrad+scratch.irrad),scratch.irrad,use_cold_multi);
                let win_l=select(fg_luminance(win_irrad),0.0,use_cold_multi);
                let unsh_l=fg_luminance(scratch.irrad);
                tot_l=win_l+unsh_l;
                emit_frac=select(0.0,win_l/max(tot_l,1e-7),win_emit && tot_l>1e-7);
                let dir_vec=win_dir*win_l+scratch.dir*unsh_l;
                let dir_len=length(dir_vec);
                dom_dir=select(eval_shading,dir_vec/dir_len,dir_len>1e-7);
                dir_sharp=select(0.0,clamp(dir_len/max(tot_l,1e-7),0.0,1.0),tot_l>1e-7);
            }

            // Non-feedback variance-clipped temporal EMA (rbank -> wbank).
            var out_irrad=tot_irrad;
            var out_dir=dom_dir;
            var out_sharp=dir_sharp;
            var out_ef=emit_frac;
            var out_pen=select(0.0,pen_px,has_pen);
            var out_n=1.0;
            var out_var=0.0;
            if nbr_n>=1.0 {
                if use_direct_ml && !has_pen {
                    let rc=scratch.var_luma;
                    let rm1=(rem_l1+rc)/(nbr_n+1.0);
                    let rm2=(rem_l2+rc*rc)/(nbr_n+1.0);
                    out_var=max(rm2-rm1*rm1,0.0);
                } else {
                    let m1=(nbr_l1+tot_l)/(nbr_n+1.0);
                    let m2=(nbr_l2+tot_l*tot_l)/(nbr_n+1.0);
                    out_var=max(m2-m1*m1,0.0);
                }
            }

            let surf_moved=select(false,s.moved,has_surf);
            let prev_w_pt=select(eval_world,s.prev_world,has_surf);
            let surf_eps=select(1e-3,s.epsilon,has_surf);

            if fg_state[3]!=0u {
                let prev_inv=fg_previous_inv();
                let prev_eye=fg_previous_eye();
                let prev_pa=fg_previous_pixel_angle();
                let prev_wpp=prev_pa*max(length(prev_w_pt-prev_eye),0.05);
                let p_tol=max(4.0*prev_wpp,4.0*surf_eps);
                let er=rdi_exp_ratio();
                var h_irrad=vec3<f32>(0.0);
                var h_dir=vec3<f32>(0.0);
                var h_sharp=0.0;
                var h_ef=0.0;
                var h_pen=0.0;
                var h_n=0.0;
                var h_var=0.0;
                var h_w=0.0;

                if fg_camera_still() && !surf_moved {
                    let g=rdi_load_guide(rbank,h_idx,half_px);
                    if g.valid && g.ph==g_c.ph && dot(g_c.normal,g.normal)>=0.96 {
                        let prev_px=rdi_subpx_xy(id.xy,g.subpx,size);
                        let tp=fg_world_from_inv(prev_px,size,g.dist,prev_inv);
                        let dp=tp-prev_w_pt;
                        if max(abs(dot(g_c.normal,dp)),abs(dot(g.normal,dp)))<=p_tol {
                            let h=rdi_load_hist(rbank,h_idx,half_px);
                            if h.valid && h.hist_n>0.0 {
                                h_irrad=h.irrad*er;
                                h_dir=h.dir;
                                h_sharp=h.dir_sharp;
                                h_ef=h.emit_frac;
                                h_pen=h.pen_px;
                                h_n=h.hist_n;
                                h_var=h.var_luma*er*er;
                                h_w=1.0;
                            }
                        }
                    }
                }
                if h_w<=1e-4 {
                    let rp=fg_reproject_pixel(prev_w_pt,size);
                    if rp.z>0.0 {
                        let fh=(rp.xy-vec2<f32>(0.5))*0.5;
                        let bp=vec2<i32>(floor(fh));
                        let fr=fh-floor(fh);
                        for(var k=0u;k<4u;k+=1u) {
                            let o=vec2<i32>(i32(k&1u),i32(k>>1u));
                            let qh=bp+o;
                            if any(qh<vec2<i32>(0)) || any(qh>=vec2<i32>(h_size)) { continue; }
                            let bw=select(1.0-fr.x,fr.x,o.x!=0)*select(1.0-fr.y,fr.y,o.y!=0);
                            if bw<=1e-4 { continue; }
                            let q_idx=u32(qh.y)*h_size.x+u32(qh.x);
                            let g=rdi_load_guide(rbank,q_idx,half_px);
                            if !g.valid || g.ph!=g_c.ph || dot(g_c.normal,g.normal)<0.96 { continue; }
                            let prev_px=rdi_subpx_xy(vec2<u32>(qh),g.subpx,size);
                            let tp=fg_world_from_inv(prev_px,size,g.dist,prev_inv);
                            let dp=tp-prev_w_pt;
                            if max(abs(dot(g_c.normal,dp)),abs(dot(g.normal,dp)))>p_tol { continue; }
                            let h=rdi_load_hist(rbank,q_idx,half_px);
                            if !h.valid || h.hist_n<=0.0 { continue; }
                            h_irrad+=h.irrad*er*bw;
                            h_dir+=h.dir*bw;
                            h_sharp+=h.dir_sharp*bw;
                            h_ef+=h.emit_frac*bw;
                            h_pen+=h.pen_px*bw;
                            h_n+=h.hist_n*bw;
                            h_var+=h.var_luma*er*er*bw;
                            h_w+=bw;
                        }
                    }
                }

                // Reject heavily-clipped half-res silhouette reprojections (h_w < 0.55) so
                // renormalizing a single surviving bilinear corner never ratchets lighting
                // sideways across curved silhouettes (cylinders, limbs) during camera motion.
                let min_hw=select(0.25,0.55,!fg_camera_still());
                if h_w>=min_hw {
                    let inv_hw=1.0/h_w;
                    h_irrad*=inv_hw;
                    h_sharp*=inv_hw;
                    h_ef*=inv_hw;
                    h_pen*=inv_hw;
                    h_n*=inv_hw;
                    h_var*=inv_hw;
                    let hd_len=length(h_dir);
                    h_dir=select(dom_dir,h_dir/hd_len,hd_len>1e-5);

                    let has_movers=fg_recently_changed();
                    let hard_relight=relight || surf_moved;
                    var local_jump=false;
                    if nbr_n>=1.0 {
                        let m1=(nbr_l1+tot_l)/(nbr_n+1.0);
                        let sig=sqrt(max((nbr_l2+tot_l*tot_l)/(nbr_n+1.0)-m1*m1,0.0));
                        let hy=fg_luminance(h_irrad);
                        local_jump=(has_movers || fg_global_relight() || rdi_local_intensity_changed())
                            && abs(hy-m1)>2.2*sig+0.06;
                        let fast_adapt=hard_relight || local_jump;
                        let cam_moving=!fg_camera_still();
                        let k_var=select(select(select(3.5,2.6,has_movers),2.8,cam_moving),1.2,fast_adapt);
                        let lo=max(m1-k_var*sig,0.0);
                        let hi=m1+k_var*sig+0.025;
                        if hy>1e-7 && (fast_adapt || hy>hi || hy<lo) {
                            h_irrad*=clamp(hy,lo,hi)/hy;
                        }
                    }
                    let fast_adapt=hard_relight || local_jump;
                    // On deterministic Top-1/Top-2 MegaLights pixels (`rem_l << tot_l`),
                    // `tot_irrad` already has near-zero variance, so use a crisp motion alpha
                    // to eliminate half-res bilinear advection lag on close curved surfaces.
                    let det_dom=select(0.0,clamp(1.0-scratch.var_luma/max(tot_l,1e-5),0.0,1.0),use_direct_ml && !has_pen);
                    let ml_move_a=mix(0.06,0.45,det_dom*det_dom);
                    let base_min_a=select(0.035,select(0.08,ml_move_a,use_direct_ml),!fg_camera_still());
                    let min_a=select(base_min_a,0.45,fast_adapt);
                    let eff_n=select(h_n,min(h_n,2.0),local_jump);
                    let alpha=max(1.0/(eff_n+1.0),min_a);
                    out_irrad=mix(h_irrad,tot_irrad,alpha);
                    let blended_dir=mix(h_dir,dom_dir,alpha);
                    let bd_len=length(blended_dir);
                    out_dir=select(dom_dir,blended_dir/bd_len,bd_len>1e-5);
                    out_sharp=mix(h_sharp,dir_sharp,alpha);
                    out_ef=mix(h_ef,emit_frac,alpha);
                    out_pen=select(h_pen*0.98,mix(h_pen,pen_px,max(alpha,0.30)),has_pen);
                    let diff_l=tot_l-fg_luminance(h_irrad);
                    out_var=mix(h_var,max(out_var,diff_l*diff_l),max(alpha,0.20));
                    out_n=min(eff_n+1.0,select(32.0,6.0,hard_relight));
                }
            }

            rdi_store_hist(wbank,h_idx,half_px,RdiHist(out_irrad,out_n,out_dir,out_pen,out_ef,true,out_var,out_sharp));
        }
    }
    workgroupBarrier();
    if lane==0u {
        let r=atomicLoad(&rdi_wg_rays);
        if r>0u { atomicAdd(&fg_requests[2u],r); }
    }
}

// ============================================================================================
// Passes 3..5: Half-res penumbra-gated à-trous (step=1 standard; step=1,2 on rdi_wide)
//              + full-res 2x2 plane-locked bilateral resolve (rdi_resolve -> gi_prepared)
// ============================================================================================
fn rdi_commit_to_gi_prepared(at:u32, n_px:u32, surf_n:vec3<f32>, h:RdiHist) {
    let emit_irrad=h.irrad*h.emit_frac;
    let local_irrad=h.irrad*(1.0-h.emit_frac);
    let mark_local=rdi_has_local_lights();
    let has_emit=any(emit_irrad>vec3<f32>(1e-7));

    if has_emit {
        let r0xy=gi_prepared[at].r0.xy;
        let c=gi_prepared[at].r2;
        let scales=bitcast<vec2<f32>>(r0xy);
        let bs=scales.y;
        let cx=unpack4x8snorm(c.x);
        let cy=unpack4x8snorm(c.y);
        let cz=unpack4x8snorm(c.z);
        let cw=unpack4x8snorm(c.w);
        var b0=vec3<f32>(cx.w,cy.x,cy.y)*bs;
        var b1=vec3<f32>(cy.z,cy.w,cz.x)*bs;
        var b2=vec3<f32>(cz.y,cz.z,cz.w)*bs;
        var b3=vec3<f32>(cw.x,cw.y,cw.z)*bs;

        let inv_exp=1.0/max(lighting.exposure,1e-30);
        let e_unexp=emit_irrad*inv_exp;
        let f_dir=select(surf_n,h.dir,dot(h.dir,surf_n)>0.0);
        let dir_l1=mix(surf_n,f_dir,clamp(dot(f_dir,surf_n)*2.0,0.0,1.0));
        let f_eff=dir_l1/max(dot(dir_l1,surf_n),0.5);
        b0+=e_unexp*0.56418958;
        b1+=e_unexp*(0.48860251*f_eff.y);
        b2+=e_unexp*(0.48860251*f_eff.z);
        b3+=e_unexp*(0.48860251*f_eff.x);

        var bmax=max(max(abs(b0.x),abs(b0.y)),abs(b0.z));
        bmax=max(bmax,max(max(abs(b1.x),abs(b1.y)),abs(b1.z)));
        bmax=max(bmax,max(max(abs(b2.x),abs(b2.y)),abs(b2.z)));
        bmax=max(bmax,max(max(abs(b3.x),abs(b3.y)),abs(b3.z)));
        let nbs=max(bmax,1e-30);
        let dh=fg_hash(at^(fg_frame()*0x27d4eb2fu));
        let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
        let dv=vec4<f32>(d);
        let b0x_hi=pack4x8snorm(vec4<f32>(0.0,0.0,0.0,b0.x/nbs+d))&0xff000000u;
        let q6=(c.x&0x00ffffffu)|b0x_hi;
        let q7=pack4x8snorm(vec4<f32>(b0.y,b0.z,b1.x,b1.y)/vec4<f32>(nbs)+dv);
        let q8=pack4x8snorm(vec4<f32>(b1.z,b2.x,b2.y,b2.z)/vec4<f32>(nbs)+dv);
        let q9=pack4x8snorm(vec4<f32>(b3.x/nbs+d,b3.y/nbs+d,b3.z/nbs+d,select(0.75,1.0,mark_local)));
        if scales.x<0.0 { gi_prepared[at].r0.x=0u; }
        gi_prepared[at].r0.y=bitcast<u32>(bmax);
        gi_prepared[at].r2=vec4<u32>(q6,q7,q8,q9);
    } else if mark_local {
        gi_prepared[at].r2.w=(gi_prepared[at].r2.w&0x00ffffffu)|0x7f000000u;
    }

    if mark_local {
        let e=rl_finite(local_irrad);
        let packed=vec4<u32>(
            pack2x16float(vec2<f32>(e.x,e.y)),
            pack2x16float(vec2<f32>(e.z,clamp(h.dir_sharp,0.0,1.0))),
            rdi_oct16_encode(h.dir),
            1u,
        );
        rdi_local_store(at,n_px,packed);
    }
}

fn rdi_filter_pass(id:vec2<u32>, lane:u32, step:i32, src_bank:u32, dst_bank:u32) {
    if lane==0u { atomicStore(&rdi_wg_rays,0u); }
    workgroupBarrier();

    let size=textureDimensions(primary_hit);
    let h_size=rdi_half_size(size);
    let in_bounds=all(id<h_size);
    let half_px=h_size.x*h_size.y;
    let h_idx=select(0u,id.y*h_size.x+id.x,in_bounds);
    let wbank=fg_write_bank();

    var g_c:RdiGuide;
    var h_c:RdiHist;
    var y_c=0.0;
    var need_filter=false;
    let step_f=f32(step);

    if in_bounds {
        g_c=rdi_load_guide(wbank,h_idx,half_px);
        if g_c.valid {
            h_c=rdi_load_hist(src_bank,h_idx,half_px);
            if h_c.valid {
                y_c=fg_luminance(h_c.irrad);
                let skip_unlit=y_c<=2.5e-4 && h_c.var_luma<=1e-6 && h_c.pen_px<0.25;
                let skip_converged=h_c.hist_n>=4.0 && h_c.pen_px<0.25 && h_c.var_luma<=1e-6;
                let skip_narrow=step>=2 && h_c.hist_n>=10.0 && h_c.pen_px<0.6 && h_c.var_luma<0.00012*y_c*y_c;
                need_filter=!(skip_unlit || skip_converged || skip_narrow);
                if need_filter { atomicOr(&rdi_wg_rays,1u); }
            }
        }
    }
    workgroupBarrier();

    if !in_bounds { return; }
    if !g_c.valid {
        rdi_store_hist(dst_bank,h_idx,half_px,RdiHist(vec3<f32>(0.0),0.0,vec3<f32>(0.0,1.0,0.0),0.0,0.0,false,0.0,0.0));
        return;
    }
    if !h_c.valid || !need_filter || atomicLoad(&rdi_wg_rays)==0u {
        rdi_store_hist(dst_bank,h_idx,half_px,h_c);
        return;
    }

    let px=rdi_subpx_xy(id,g_c.subpx,size);
    let ray=primary_ray(px,size);
    let dir_base=ray.far-ray.near;
    let inv_dir_len=inverseSqrt(max(dot(dir_base,dir_base),1e-30));
    let dx_dir=ray.dx_far-ray.dx_near;
    let dy_dir=ray.dy_far-ray.dy_near;
    let p_c=fma(dir_base*inv_dir_len,vec3<f32>(g_c.dist),ray.near);
    let pa=length(dx_dir)*inv_dir_len;
    let wpp_h=2.0*pa*max(g_c.dist,0.05);
    let plane_tol=max(2.5*wpp_h*step_f,0.015);

    var var_gauss=h_c.var_luma;
    if step==1 {
        var v_acc=h_c.var_luma*2.0;
        var v_w=2.0;
        let v_offs=array<vec2<i32>,4>(vec2<i32>(-1,0),vec2<i32>(1,0),vec2<i32>(0,-1),vec2<i32>(0,1));
        for(var vi=0u;vi<4u;vi+=1u) {
            let vq=vec2<i32>(id)+v_offs[vi];
            if any(vq<vec2<i32>(0)) || any(vq>=vec2<i32>(h_size)) { continue; }
            let v_idx=u32(vq.y)*h_size.x+u32(vq.x);
            let vg=rdi_load_guide(wbank,v_idx,half_px);
            if !vg.valid || vg.ph!=g_c.ph || dot(g_c.normal,vg.normal)<0.94 { continue; }
            let vh=rdi_load_hist(src_bank,v_idx,half_px);
            if !vh.valid { continue; }
            v_acc+=vh.var_luma;
            v_w+=1.0;
        }
        var_gauss=v_acc/v_w;
    }
    let std_c=sqrt(max(var_gauss,0.0));
    let soft_pen=smoothstep(0.5,4.0,h_c.pen_px);
    let young=clamp(1.0-(h_c.hist_n-1.0)/7.0,0.0,1.0);
    let cold_frame=h_c.hist_n<=1.5;
    let cold_boost=select(0.0,young,soft_pen>0.15);
    let k_sig=mix(mix(2.2,3.8,soft_pen),4.6,cold_boost)+select(0.0,0.8,cold_frame && (soft_pen>0.15 || y_c<=1e-4));
    let rel_sig=mix(0.025,0.22,soft_pen)+cold_boost*0.30;
    let sigma_floor=0.008+cold_boost*0.045;

    var irrad_sum=h_c.irrad;
    var dir_sum=h_c.dir;
    var sharp_sum=h_c.dir_sharp;
    var ef_sum=h_c.emit_frac;
    var pen_sum=h_c.pen_px;
    var pen_max=h_c.pen_px;
    var var_sum=h_c.var_luma;
    var w_sum=1.0;
    var sp_m1=y_c;
    var sp_m2=y_c*y_c;
    var sp_cnt=1.0;
    let kw=array<f32,3>(0.25,0.5,0.25);

    for(var dy=-1;dy<=1;dy+=1) {
        for(var dx=-1;dx<=1;dx+=1) {
            if dx==0 && dy==0 { continue; }
            let ox=dx*step;
            let oy=dy*step;
            let q=vec2<i32>(id)+vec2<i32>(ox,oy);
            if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) { continue; }
            if step>1 {
                let mx=dx*(step/2);
                let my=dy*(step/2);
                let m=vec2<i32>(id)+vec2<i32>(mx,my);
                let gm=rdi_load_guide(wbank,u32(m.y)*h_size.x+u32(m.x),half_px);
                if !gm.valid || gm.ph!=g_c.ph || dot(g_c.normal,gm.normal)<0.94 { continue; }
                let m_px=rdi_subpx_xy(vec2<u32>(m),gm.subpx,size);
                let m_off=vec2<f32>(vec2<i32>(m_px)-vec2<i32>(px));
                let m_near=fma(ray.dx_near,vec3<f32>(m_off.x),fma(ray.dy_near,vec3<f32>(m_off.y),ray.near));
                let m_dir=normalize(fma(dx_dir,vec3<f32>(m_off.x),fma(dy_dir,vec3<f32>(m_off.y),dir_base)));
                let dm=fma(m_dir,vec3<f32>(gm.dist),m_near)-p_c;
                if max(abs(dot(g_c.normal,dm)),abs(dot(gm.normal,dm)))>plane_tol { continue; }
            }
            let q_idx=u32(q.y)*h_size.x+u32(q.x);
            let g_q=rdi_load_guide(wbank,q_idx,half_px);
            if !g_q.valid || g_q.ph!=g_c.ph { continue; }
            let nd=dot(g_c.normal,g_q.normal);
            if nd<0.94 { continue; }
            let q_px=rdi_subpx_xy(vec2<u32>(q),g_q.subpx,size);
            let off_px=vec2<f32>(vec2<i32>(q_px)-vec2<i32>(px));
            let q_near=fma(ray.dx_near,vec3<f32>(off_px.x),fma(ray.dy_near,vec3<f32>(off_px.y),ray.near));
            let q_dir=normalize(fma(dx_dir,vec3<f32>(off_px.x),fma(dy_dir,vec3<f32>(off_px.y),dir_base)));
            let dp=fma(q_dir,vec3<f32>(g_q.dist),q_near)-p_c;
            let perr=max(abs(dot(g_c.normal,dp)),abs(dot(g_q.normal,dp)));
            if perr>plane_tol { continue; }
            let h_q=rdi_load_hist(src_bank,q_idx,half_px);
            if !h_q.valid { continue; }

            let y_q=fg_luminance(h_q.irrad);
            if step==1 && cold_frame {
                sp_m1+=y_q;
                sp_m2+=y_q*y_q;
                sp_cnt+=1.0;
            }
            let dy_l=abs(y_q-y_c);
            if h_q.pen_px>pen_max && dy_l<0.55*max(y_c,y_q)+0.04 {
                pen_max=h_q.pen_px;
            }
            let std_q=sqrt(max(h_q.var_luma,0.0));
            let young_sym=select(0.0,clamp(1.0-(h_c.hist_n-1.0)/3.0,0.0,1.0),h_c.pen_px>0.25 || y_c<=1e-4);
            let sym_mix=max(max(soft_pen,cold_boost),young_sym);
            let std_eff=mix(std_c,max(std_c,std_q*0.30),sym_mix);
            let y_ref=mix(y_c,0.5*(y_c+y_q),sym_mix);
            let sigma_y=max(k_sig*std_eff+rel_sig*y_ref+sigma_floor,1e-4);
            let lw=exp(-dy_l/sigma_y);
            let n2=nd*nd;let n4=n2*n2;let n8=n4*n4;let n16=n8*n8;
            let pw=exp(-perr*perr/(2.0*max(plane_tol*plane_tol*0.25,1e-8)));
            let k_w=(kw[dx+1]*kw[dy+1])*4.0;
            let w=k_w*n16*pw*lw;
            if w<=1e-5 { continue; }
            irrad_sum+=h_q.irrad*w;
            dir_sum+=h_q.dir*w;
            sharp_sum+=h_q.dir_sharp*w;
            ef_sum+=h_q.emit_frac*w;
            pen_sum+=h_q.pen_px*w;
            var_sum+=h_q.var_luma*w*w;
            w_sum+=w;
        }
    }

    let inv_w=1.0/w_sum;
    let dlen=length(dir_sum);
    let out_pen=max(pen_sum*inv_w,pen_max*0.92);
    var out_var=min(var_sum*inv_w*inv_w*1.6,max(h_c.var_luma,var_gauss));
    if step==1 && cold_frame && sp_cnt>=3.0 && (h_c.pen_px>0.25 || h_c.emit_frac>0.0) {
        let m1_3=sp_m1/sp_cnt;
        let sp_var=max(sp_m2/sp_cnt-m1_3*m1_3,0.0);
        out_var=max(out_var,sp_var);
    }
    let out_h=RdiHist(
        irrad_sum*inv_w,
        h_c.hist_n,
        select(h_c.dir,dir_sum/dlen,dlen>1e-5),
        out_pen,
        clamp(ef_sum*inv_w,0.0,1.0),
        true,
        out_var,
        clamp(sharp_sum*inv_w,0.0,1.0),
    );
    rdi_store_hist(dst_bank,h_idx,half_px,out_h);
}

@compute @workgroup_size(8,4) fn rdi_filter_1(
    @builtin(global_invocation_id) id:vec3<u32>,
    @builtin(local_invocation_index) lane:u32,
) {
    rdi_filter_pass(id.xy,lane,1,fg_write_bank(),2u);
}

@compute @workgroup_size(8,4) fn rdi_filter_2(
    @builtin(global_invocation_id) id:vec3<u32>,
    @builtin(local_invocation_index) lane:u32,
) {
    rdi_filter_pass(id.xy,lane,2,2u,fg_read_bank());
}

// ============================================================================================
// Pass 5: rdi_resolve — Full-res 2x2 plane-locked bilateral upsample -> gi_prepared + rdi_local
// ============================================================================================
@compute @workgroup_size(8,4) fn rdi_resolve(@builtin(global_invocation_id) grid:vec3<u32>) {
    let id=grid.xy+primary_region.xy;
    let size=textureDimensions(primary_hit);
    if any(id>=size) || any(id>=primary_region.zw) { return; }
    if textureLoad(primary_tiles,id/PRIMARY_TILE,0).x==0u { return; }
    let s=fg_surface(id,size);
    if s.placement==0u { return; }

    let h_size=rdi_half_size(size);
    let half_px=h_size.x*h_size.y;
    let n_px=size.x*size.y;
    let at=id.y*size.x+id.x;
    let wbank=fg_write_bank();
    let src_bank=fg_read_bank();
    let ph8=rdi_ph8(s.placement);

    let ray=primary_ray(id,size);
    let dir_base=ray.far-ray.near;
    let inv_dir_len=inverseSqrt(max(dot(dir_base,dir_base),1e-30));
    let dx_dir=ray.dx_far-ray.dx_near;
    let dy_dir=ray.dy_far-ray.dy_near;
    let dist=length(s.world-ray.near);
    let pa=length(dx_dir)*inv_dir_len;
    let wpp=pa*max(dist,0.05);
    let plane_tol=max(2.5*wpp,4.0*s.epsilon);

    // Half-res cells anchor at (2*hx, 2*hy), so full-res pixel `id` maps to fh = id * 0.5:
    // even pixels get exact 1.0 weight on their own traced cell, odd pixels interpolate cleanly.
    let fh=vec2<f32>(id)*0.5;
    let base_h=vec2<i32>(floor(fh));
    let fr=fh-floor(fh);

    var irrad_sum=vec3<f32>(0.0);
    var dir_sum=vec3<f32>(0.0);
    var sharp_sum=0.0;
    var ef_sum=0.0;
    var w_tot=0.0;

    for(var k=0u;k<4u;k+=1u) {
        let o=vec2<i32>(i32(k&1u),i32(k>>1u));
        let bw=select(1.0-fr.x,fr.x,o.x!=0)*select(1.0-fr.y,fr.y,o.y!=0);
        if bw<=1e-4 { continue; }
        let q=base_h+o;
        if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) { continue; }
        let q_idx=u32(q.y)*h_size.x+u32(q.x);
        let g_q=rdi_load_guide(wbank,q_idx,half_px);
        if !g_q.valid { continue; }
        let nd=dot(s.normal,g_q.normal);
        if nd<0.88 { continue; }
        let q_px=rdi_subpx_xy(vec2<u32>(q),g_q.subpx,size);
        let off_px=vec2<f32>(vec2<i32>(q_px)-vec2<i32>(id));
        let q_near=fma(ray.dx_near,vec3<f32>(off_px.x),fma(ray.dy_near,vec3<f32>(off_px.y),ray.near));
        let q_dir=normalize(fma(dx_dir,vec3<f32>(off_px.x),fma(dy_dir,vec3<f32>(off_px.y),dir_base)));
        let q_world=fma(q_dir,vec3<f32>(g_q.dist),q_near);
        let dp=q_world-s.world;
        let perr=abs(dot(unit_normal(s.normal+g_q.normal),dp));
        if perr>plane_tol { continue; }
        let h_q=rdi_load_hist(src_bank,q_idx,half_px);
        if !h_q.valid { continue; }

        let n2=nd*nd;let n4=n2*n2;let n8=n4*n4;
        let pw=exp(-perr*perr/(2.0*max(plane_tol*plane_tol*0.25,1e-8)));
        let id_w=select(0.15,1.0,g_q.ph==ph8);
        let w=bw*n8*pw*id_w;
        if w<=1e-6 { continue; }
        irrad_sum+=h_q.irrad*w;
        dir_sum+=h_q.dir*(fg_luminance(h_q.irrad)*w+1e-6*w);
        sharp_sum+=h_q.dir_sharp*w;
        ef_sum+=h_q.emit_frac*w;
        w_tot+=w;
    }

    // Relaxed 3x3 fallback for 1-px thin silhouettes, bevels, and curved corners.
    if w_tot<=1e-6 {
        let own_h=vec2<i32>(id>>vec2<u32>(1u));
        for(var dy=-1;dy<=1;dy+=1) {
            for(var dx=-1;dx<=1;dx+=1) {
                let q=own_h+vec2<i32>(dx,dy);
                if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) { continue; }
                let q_idx=u32(q.y)*h_size.x+u32(q.x);
                let g_q=rdi_load_guide(wbank,q_idx,half_px);
                if !g_q.valid { continue; }
                let nd=dot(s.normal,g_q.normal);
                if nd<0.0 { continue; }
                let h_q=rdi_load_hist(src_bank,q_idx,half_px);
                if !h_q.valid { continue; }
                let q_px=rdi_subpx_xy(vec2<u32>(q),g_q.subpx,size);
                let off_px=vec2<f32>(vec2<i32>(q_px)-vec2<i32>(id));
                let q_near=fma(ray.dx_near,vec3<f32>(off_px.x),fma(ray.dy_near,vec3<f32>(off_px.y),ray.near));
                let q_dir=normalize(fma(dx_dir,vec3<f32>(off_px.x),fma(dy_dir,vec3<f32>(off_px.y),dir_base)));
                let q_world=fma(q_dir,vec3<f32>(g_q.dist),q_near);
                let dp=q_world-s.world;
                let perr=max(abs(dot(s.normal,dp)),abs(dot(g_q.normal,dp)));
                let id_w=select(0.15,1.0,g_q.ph==ph8);
                let w=max(nd,0.05)*id_w/(1.0+perr/max(plane_tol,1e-4));
                irrad_sum+=h_q.irrad*w;
                dir_sum+=h_q.dir*(fg_luminance(h_q.irrad)*w+1e-6*w);
                sharp_sum+=h_q.dir_sharp*w;
                ef_sum+=h_q.emit_frac*w;
                w_tot+=w;
            }
        }
    }

    var out_h=RdiHist(vec3<f32>(0.0),1.0,s.normal,0.0,0.0,true,0.0,0.0);
    if w_tot>1e-6 {
        let inv_w=1.0/w_tot;
        let dlen=length(dir_sum);
        out_h.irrad=irrad_sum*inv_w;
        out_h.dir=select(s.normal,dir_sum/dlen,dlen>1e-6);
        out_h.dir_sharp=clamp(sharp_sum*inv_w,0.0,1.0);
        out_h.emit_frac=clamp(ef_sum*inv_w,0.0,1.0);
    }
    rdi_commit_to_gi_prepared(at,n_px,s.normal,out_h);
}
