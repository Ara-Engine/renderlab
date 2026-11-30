// U-RTVIS deferred reflection composite + Virtual-Depth ReBLUR spatiotemporal specular denoiser
// (docs/design-reflection-pass.md, docs/design-core-pipeline.md Slice 3):
//   Pass 1 (rl_scatter_fs): scatters each listed glossy pixel's raw 1-SPP sample + hit distance
//     into glossy_raw (a = hit_t + 1, or -1 for checkerboard-skipped rough pixels) and packs
//     (oct8x2(normal) | f16(alpha)<<16, world.xyz) into glossy_meta[wbank].
//   Pass 2 (rl_atrous1_fs): reconstructs checkerboard-skipped rough pixels, suppresses isolated
//     1-pixel VNDF outliers, reprojects previous-frame history using virtual hit-depth parallax
//     for glossy surfaces (rough < 0.30, falling back to surface reprojection on curved silhouettes
//     or rough >= 0.30), applies per-channel 3x3 neighborhood variance clipping, writes pure
//     non-feedback temporal history to glossy_hist[wbank], and writes step-1 output to glossy_ping.
//   Pass 3 (rl_filter_fs): hit-distance- and roughness-scaled edge-aware à-trous (razor-sharp
//     contact reflections at small hit_t, velvety smooth distant glossy lobes) + additive HDR
//     composite (w * reflectance * rgb, keeping HDR alpha = TR1 view hint).
//   Exact mirrors (rough < 0.05) bypass all spatial and temporal filtering cleanly.
struct RlGlossyEntries { count:u32, header:array<u32,3>, entries:array<vec4<u32>> };
@group(0) @binding(0) var<storage,read> rl_glossy:RlGlossyEntries;
@group(0) @binding(1) var rl_samples:texture_2d<f32>;
@group(0) @binding(2) var rl_reflectance:texture_2d<f32>;
// 112-byte uniform: previous unjittered VP, current eye + exposure ratio, lone/strata/valid/still, flags.
struct RlCompositeFrame {
    prev_vp:mat4x4<f32>,
    eye_exp:vec4<f32>,
    params:vec4<f32>,
    flags:vec4<u32>,
};
@group(0) @binding(3) var<uniform> rl_composite_frame:RlCompositeFrame;
// Denoiser inputs (bindings 4-8, bound by rl_atrous1_fs / rl_filter_fs).
@group(0) @binding(4) var rl_glossy_raw:texture_2d<f32>;
@group(0) @binding(5) var rl_glossy_meta:texture_2d<u32>;
@group(0) @binding(6) var rl_primary_hit:texture_2d<u32>;
@group(0) @binding(7) var rl_glossy_hist:texture_2d<f32>;
@group(0) @binding(8) var rl_glossy_prev_meta:texture_2d<u32>;
const RL_LUMA:vec3<f32>=vec3<f32>(0.2126,0.7152,0.0722);

fn rl_oct_decode(word:u32)->vec3<f32> {
    let e=unpack2x16snorm(word);
    let z=1.0-abs(e.x)-abs(e.y);
    let sign=select(vec2<f32>(-1.0),vec2<f32>(1.0),e>=vec2<f32>(0.0));
    let xy=select((vec2<f32>(1.0)-abs(e.yx))*sign,e,z>=0.0);
    return normalize(vec3<f32>(xy,z));
}
fn rl_pack_meta_x(n_oct16:u32, alpha:f32)->u32 {
    let e=unpack2x16snorm(n_oct16);
    let n8=pack4x8snorm(vec4<f32>(e,0.0,0.0))&0xffffu;
    let a16=pack2x16float(vec2<f32>(clamp(alpha,1e-4,1.0),0.0))&0xffffu;
    return n8|(a16<<16u);
}
fn rl_unpack_meta_n(word:u32)->vec3<f32> {
    let e=unpack4x8snorm(word&0xffffu).xy;
    let z=1.0-abs(e.x)-abs(e.y);
    let sign=select(vec2<f32>(-1.0),vec2<f32>(1.0),e>=vec2<f32>(0.0));
    let xy=select((vec2<f32>(1.0)-abs(e.yx))*sign,e,z>=0.0);
    return normalize(vec3<f32>(xy,z));
}
fn rl_unpack_meta_alpha(word:u32)->f32 {
    return max(unpack2x16float(word>>16u).x,1e-4);
}
fn rl_reproject_px(world:vec3<f32>, size:vec2<f32>)->vec3<f32> {
    let clip=rl_composite_frame.prev_vp*vec4<f32>(world,1.0);
    if clip.w<=1e-6 { return vec3<f32>(-1.0); }
    let ndc=clip.xyz/clip.w;
    if any(abs(ndc.xy)>vec2<f32>(1.0)) || ndc.z<0.0 || ndc.z>1.0 { return vec3<f32>(-1.0); }
    return vec3<f32>((ndc.x*0.5+0.5)*size.x,(0.5-ndc.y*0.5)*size.y,1.0);
}

struct RlCompositePoint { @builtin(position) position:vec4<f32>, @location(0) @interpolate(flat) entry:u32 };
// An entry's point at its pixel's centre.
@vertex fn rl_composite_vs(@builtin(vertex_index) entry:u32)->RlCompositePoint {
    let pixel=rl_glossy.entries[entry*3u+2u].x;
    let size=vec2<f32>(textureDimensions(rl_reflectance));
    let centre=vec2<f32>(f32(pixel&0xffffu),f32(pixel>>16u))+0.5;
    let ndc=vec2<f32>(centre.x/size.x*2.0-1.0,1.0-centre.y/size.y*2.0);
    return RlCompositePoint(vec4<f32>(ndc,0.0,1.0),entry);
}
// Unweighted strata mean (rgb) and encoded hit distance (a = hit_t + 1.0 when valid, 0.0 otherwise).
fn rl_entry_mean(entry:u32)->vec4<f32> {
    let b=rl_glossy.entries[entry*3u+1u];
    let c=rl_glossy.entries[entry*3u+2u];
    let first=c.y;
    let count=(b.w>>16u)&31u;
    if count==0u {return vec4<f32>(0.0);}
    let width=u32(textureDimensions(rl_samples).x);
    var sum=vec3<f32>(0.0);var top=vec4<f32>(0.0);var dist_sum=0.0;var valid=0u;
    for(var k=0u;k<count;k+=1u) {
        let slot=first+k;
        let s=textureLoad(rl_samples,vec2<i32>(vec2<u32>(slot%width,slot/width)),0);
        if !(s.a>0.0) {continue;}
        sum+=s.rgb;
        dist_sum+=max(s.a-1.0,0.0);
        let level=dot(s.rgb,RL_LUMA);
        if level>top.w {top=vec4<f32>(s.rgb,level);}
        valid+=1u;
    }
    if valid==0u {return vec4<f32>(0.0);}
    let lone=rl_composite_frame.params.x;
    if lone>0.0 && valid>1u && f32(valid)>=rl_composite_frame.params.y {
        let rest=max(dot(sum,RL_LUMA)-top.w,0.0)*lone;
        if top.w>rest {sum-=top.rgb*(1.0-rest/top.w);}
    }
    let inv_v=1.0/f32(valid);
    return vec4<f32>(sum*inv_v,min(dist_sum*inv_v+1.0,65000.0));
}
@fragment fn rl_composite_fs(point:RlCompositePoint)->@location(0) vec4<f32> {
    let c=rl_glossy.entries[point.entry*3u+2u];
    let p=vec2<i32>(vec2<u32>(c.x&0xffffu,c.x>>16u));
    let reflectance=textureLoad(rl_reflectance,p,0);
    if !(reflectance.a>0.0) {return vec4<f32>(0.0);}
    let mean=rl_entry_mean(point.entry);
    if mean.a<=0.0 {return vec4<f32>(0.0);}
    return vec4<f32>(reflectance.a*reflectance.rgb*mean.rgb,0.0);
}
// Pass 1: scatter raw 1-SPP sample + encoded hit distance (a = hit_t + 1.0, or -1.0 if checkerboard
// skipped) and packed geometry (oct8x2(n) | f16(alpha)<<16, world.xyz) into glossy_meta[wbank].
struct RlScatterOut { @location(0) raw:vec4<f32>, @location(1) geom:vec4<u32> };
@fragment fn rl_scatter_fs(point:RlCompositePoint)->RlScatterOut {
    let a=rl_glossy.entries[point.entry*3u];
    let b=rl_glossy.entries[point.entry*3u+1u];
    let c=rl_glossy.entries[point.entry*3u+2u];
    let p=vec2<i32>(vec2<u32>(c.x&0xffffu,c.x>>16u));
    let reflectance=textureLoad(rl_reflectance,p,0);
    if !(reflectance.a>0.0) {return RlScatterOut(vec4<f32>(0.0),vec4<u32>(0u));}
    let alpha=max(unpack2x16float(b.w&0xffffu).x,1e-4);
    let geom_meta=vec4<u32>(rl_pack_meta_x(b.x,alpha),a.x,a.y,a.z);
    let count=(b.w>>16u)&31u;
    if count==0u {
        return RlScatterOut(vec4<f32>(0.0,0.0,0.0,-1.0),geom_meta);
    }
    let mean=rl_entry_mean(point.entry);
    if mean.a<=0.0 {return RlScatterOut(vec4<f32>(0.0),vec4<u32>(0u));}
    return RlScatterOut(mean,geom_meta);
}

// Bilinear previous-frame history sample validated against co-planar geometry and roughness.
fn rl_sample_history(
    rp:vec3<f32>,
    size:vec2<i32>,
    o:vec3<f32>,
    n:vec3<f32>,
    alpha:f32,
    plane_tol:f32,
    alpha_tol:f32,
    min_ndot:f32,
)->vec4<f32> {
    if rp.z<=0.0 { return vec4<f32>(0.0); }
    let f=rp.xy-vec2<f32>(0.5);
    let bp=vec2<i32>(floor(f));
    let fr=f-floor(f);
    var sum_rgb=vec3<f32>(0.0);
    var sum_n=0.0;
    var sum_w=0.0;
    for(var k=0u;k<4u;k+=1u) {
        let off=vec2<i32>(i32(k&1u),i32(k>>1u));
        let q=bp+off;
        if any(q<vec2<i32>(0)) || any(q>=size) { continue; }
        let bw=select(1.0-fr.x,fr.x,off.x!=0)*select(1.0-fr.y,fr.y,off.y!=0);
        if bw<=1e-4 { continue; }
        let hq=textureLoad(rl_glossy_hist,q,0);
        if !(hq.a>0.0) { continue; }
        let mq=textureLoad(rl_glossy_prev_meta,q,0);
        let nq=rl_unpack_meta_n(mq.x);
        if dot(n,nq)<min_ndot { continue; }
        let aq=rl_unpack_meta_alpha(mq.x);
        if abs(aq-alpha)>alpha_tol { continue; }
        let oq=bitcast<vec3<f32>>(mq.yzw);
        let delta=oq-o;
        let ndot=dot(n,nq);
        let tol=plane_tol+0.35*length(delta)*sqrt(max(1.0-ndot*ndot,0.0));
        if max(abs(dot(delta,n)),abs(dot(delta,nq)))>tol { continue; }
        sum_rgb+=hq.rgb*bw;
        sum_n+=hq.a*bw;
        sum_w+=bw;
    }
    if sum_w<0.25 { return vec4<f32>(0.0); }
    let inv_w=1.0/sum_w;
    return vec4<f32>(sum_rgb*inv_w,sum_n*inv_w);
}

// Pass 2 (Virtual-Depth ReBLUR spatiotemporal accumulate):
// Writes non-feedback temporal history to glossy_hist[wbank] and step-1 output to glossy_ping.
struct RlTemporalOut { @location(0) ping:vec4<f32>, @location(1) hist:vec4<f32> };
@fragment fn rl_atrous1_fs(point:RlCompositePoint)->RlTemporalOut {
    let a=rl_glossy.entries[point.entry*3u];
    let b=rl_glossy.entries[point.entry*3u+1u];
    let c=rl_glossy.entries[point.entry*3u+2u];
    let p=vec2<i32>(vec2<u32>(c.x&0xffffu,c.x>>16u));
    let center=textureLoad(rl_glossy_raw,p,0);
    if center.a==0.0 { return RlTemporalOut(vec4<f32>(0.0),vec4<f32>(0.0)); }
    let missing=center.a<0.0;
    let alpha=max(unpack2x16float(b.w&0xffffu).x,1e-4);
    let rough=sqrt(alpha);
    // Exact mirrors (rough < 0.05) trace one exact ray with zero directional variance: pass untouched.
    if !missing && rough<0.05 {
        return RlTemporalOut(center,vec4<f32>(center.rgb,1.0));
    }

    let size=vec2<i32>(textureDimensions(rl_glossy_raw));
    let id=textureLoad(rl_primary_hit,p,0).x;
    let n=rl_oct_decode(b.x);
    let o=bitcast<vec3<f32>>(a.xyz);
    let footprint=max(unpack2x16float(a.w).x,1e-4);
    let base_plane_tol=max(0.05,2.0*footprint);
    let inv_alpha=2.0/max(alpha,0.02);

    // 3x3 co-planar neighborhood: gathers per-channel mean/variance for temporal clipping,
    // reconstructs checkerboard-skipped pixels, and catches isolated 1-pixel VNDF outliers.
    var m1=select(vec3<f32>(0.0),center.rgb,!missing);
    var m2=select(vec3<f32>(0.0),center.rgb*center.rgb,!missing);
    var m_w=select(0.0,1.0,!missing);
    var sp_sum=select(vec3<f32>(0.0),center.rgb,!missing);
    var sp_w=select(0.0,1.0,!missing);
    var nbr_rgb=vec3<f32>(0.0);
    var nbr_w=0.0;
    var ht_sum=select(0.0,max(center.a-1.0,0.0),!missing);
    var ht_w=select(0.0,1.0,!missing);
    var top_rgb=select(vec3<f32>(0.0),center.rgb,!missing);
    var top_luma=select(0.0,dot(max(center.rgb,vec3<f32>(0.0)),RL_LUMA),!missing);
    var top_w=select(0.0,1.0,!missing);
    var min_ndot=1.0;

    for(var y=-1;y<=1;y+=1) {
        for(var x=-1;x<=1;x+=1) {
            if x==0 && y==0 { continue; }
            let q=p+vec2<i32>(x,y);
            if any(q<vec2<i32>(0)) || any(q>=size) { continue; }
            let rq=textureLoad(rl_glossy_raw,q,0);
            if !(rq.a>0.0) { continue; }
            if textureLoad(rl_primary_hit,q,0).x!=id { continue; }
            let mq=textureLoad(rl_glossy_meta,q,0);
            let nq=rl_unpack_meta_n(mq.x);
            let ndot=dot(n,nq);
            if ndot<0.82 { continue; }
            min_ndot=min(min_ndot,ndot);
            let aq=rl_unpack_meta_alpha(mq.x);
            let oq=bitcast<vec3<f32>>(mq.yzw);
            let delta=oq-o;
            let plane_err=abs(dot(delta,n));
            let plane_tol=base_plane_tol+0.40*length(delta)*sqrt(max(1.0-ndot*ndot,0.0));
            if plane_err>plane_tol { continue; }
            let n2=ndot*ndot;
            let n4=n2*n2;
            let pr=plane_err/plane_tol;
            let w=exp(-f32(x*x+y*y)*0.30-abs(aq-alpha)*inv_alpha-2.0*pr*pr)*n4;
            if w<=1e-4 { continue; }
            m1+=rq.rgb*w;
            m2+=rq.rgb*rq.rgb*w;
            m_w+=w;
            sp_sum+=rq.rgb*w;
            sp_w+=w;
            nbr_rgb+=rq.rgb*w;
            nbr_w+=w;
            ht_sum+=max(rq.a-1.0,0.0)*w;
            ht_w+=w;
            let l=dot(max(rq.rgb,vec3<f32>(0.0)),RL_LUMA);
            if l>top_luma { top_luma=l; top_rgb=rq.rgb; top_w=w; }
        }
    }

    // Relaxed same-placement fallback for thin curved checkerboard-skipped pixels.
    if missing && sp_w<=1e-5 {
        for(var y=-1;y<=1;y+=1) {
            for(var x=-1;x<=1;x+=1) {
                if x==0 && y==0 { continue; }
                let q=p+vec2<i32>(x,y);
                if any(q<vec2<i32>(0)) || any(q>=size) { continue; }
                let rq=textureLoad(rl_glossy_raw,q,0);
                if !(rq.a>0.0) || textureLoad(rl_primary_hit,q,0).x!=id { continue; }
                let w=select(0.5,1.0,x==0 || y==0);
                sp_sum+=rq.rgb*w;
                sp_w+=w;
                m1+=rq.rgb*w;
                m2+=rq.rgb*rq.rgb*w;
                m_w+=w;
                ht_sum+=max(rq.a-1.0,0.0)*w;
                ht_w+=w;
            }
        }
    }
    if sp_w<=1e-5 { return RlTemporalOut(vec4<f32>(0.0),vec4<f32>(0.0)); }

    // Suppress isolated single-tap fireflies before temporal accumulation (including on dark
    // shadowed surfaces AND object silhouettes where only 1-2 coplanar neighbors exist!).
    // Near-mirrors (rough < 0.08) keep true pinpoint specular highlights untouched.
    var sp_clean=sp_sum;
    let rest_w=sp_w-top_w;
    if rough>=0.08 && rest_w>=1.0 && top_luma>1e-5 {
        let rest_mean=max(dot(max(sp_sum-top_rgb*top_w,vec3<f32>(0.0)),RL_LUMA)/rest_w,0.0);
        let cap=3.0*rest_mean+0.06;
        if top_luma>cap {
            sp_clean-=top_rgb*top_w*(1.0-cap/top_luma);
        }
    }
    let spatial_rgb=sp_clean/sp_w;
    let raw_ht=max(center.a-1.0,0.0);
    let avg_ht=ht_sum/max(ht_w,1e-5);
    // NRD ReBLUR hit-distance stabilization: keep exact hit_t on sharp mirrors (rough < 0.08)
    // and smoothly stabilize 1-SPP hit_t jitter on glossy lobes so lobe_px doesn't punch raw
    // unfiltered pixels into Stage 0 / Stage 1.
    let hit_t=select(mix(raw_ht,avg_ht,smoothstep(0.08,0.20,rough)),avg_ht,missing);
    let enc_t=min(hit_t+1.0,65000.0);

    var cur_rgb=select(center.rgb,spatial_rgb,missing);
    if !missing && rough>=0.08 && nbr_w>=0.8 {
        let c_luma=dot(max(cur_rgb,vec3<f32>(0.0)),RL_LUMA);
        let n_luma=dot(max(nbr_rgb/nbr_w,vec3<f32>(0.0)),RL_LUMA);
        let cap=3.0*n_luma+0.06;
        if c_luma>cap {
            cur_rgb*=cap/c_luma;
        }
    }

    // Curvature-aware Virtual-Depth ReBLUR temporal reprojection (NRD Zhdan 2020-2021):
    // - Planar surfaces (curv < 0.004, rough < 0.30): virtual reflected-point parallax tracks
    //   puddles/floors with zero lag.
    // - Curved surfaces (spheres/cylinders, curv >= 0.004): surface reprojection with curved-normal
    //   tolerance avoids virtual-point misses and sustains 16-20 frame temporal convergence.
    let prev_valid=rl_composite_frame.params.z>0.5;
    let has_movers=(rl_composite_frame.flags.y&1u)!=0u;
    let emitter_moved=(rl_composite_frame.flags.y&2u)!=0u;
    let still=rl_composite_frame.params.w>0.5;
    let exp_ratio=rl_composite_frame.eye_exp.w;
    let alpha_tol=max(0.08,alpha*0.6);
    let curved=(1.0-min_ndot)>=0.004;
    let hist_ndot=select(0.88,0.82,curved);
    var hist=vec4<f32>(0.0);
    var used_virtual=false;

    if prev_valid {
        if still {
            let hq=textureLoad(rl_glossy_hist,p,0);
            if hq.a>0.0 {
                let mq=textureLoad(rl_glossy_prev_meta,p,0);
                let nq=rl_unpack_meta_n(mq.x);
                let aq=rl_unpack_meta_alpha(mq.x);
                let oq=bitcast<vec3<f32>>(mq.yzw);
                if dot(n,nq)>=0.90 && abs(aq-alpha)<=alpha_tol && abs(dot(oq-o,n))<=base_plane_tol {
                    hist=hq;
                    used_virtual=true;
                }
            }
        } else {
            let fsize=vec2<f32>(size);
            if !curved && rough<0.30 && hit_t>0.05 {
                let eye=rl_composite_frame.eye_exp.xyz;
                let v_ray=o-eye;
                let cam_dist=length(v_ray);
                let v_dir=v_ray/max(cam_dist,1e-5);
                let p_virt=eye+v_dir*(cam_dist+min(hit_t,500.0));
                let rp_v=rl_reproject_px(p_virt,fsize);
                hist=rl_sample_history(rp_v,size,o,n,alpha,base_plane_tol*1.5,alpha_tol,hist_ndot);
                used_virtual=hist.a>0.0;
            }
            if !(hist.a>0.0) {
                let rp_s=rl_reproject_px(o,fsize);
                hist=rl_sample_history(rp_s,size,o,n,alpha,base_plane_tol*1.8,alpha_tol,hist_ndot);
            }
        }
    }

    var acc_rgb=cur_rgb;
    var out_n=select(1.0,0.5,missing);
    if hist.a>0.0 {
        let h_raw=hist.rgb*exp_ratio;
        var h_rgb=h_raw;
        var h_n=hist.a;
        if m_w>=2.0 {
            let mean_c=m1/m_w;
            let var_c=max(m2/m_w-mean_c*mean_c,vec3<f32>(0.0));
            let sig_c=sqrt(var_c);
            var k_var=select(select(2.5,2.8,used_virtual || curved),3.2,still);
            if has_movers { k_var=min(k_var,select(2.2,2.5,still)); }
            if emitter_moved { k_var=1.2; }
            let lo=max(mean_c-k_var*sig_c,vec3<f32>(0.0));
            let hi=mean_c+k_var*sig_c+vec3<f32>(0.015);
            h_rgb=clamp(h_raw,lo,hi);
            // Snap history length when a moving reflected object or emitter enters/leaves this
            // pixel (zero ghost trails), without thrashing history during static-world panning.
            let raw_l=dot(max(h_raw,vec3<f32>(0.0)),RL_LUMA);
            let clp_l=dot(max(h_rgb,vec3<f32>(0.0)),RL_LUMA);
            let snap_jump=select(
                abs(raw_l-clp_l)>0.65*max(raw_l,clp_l)+0.25,
                abs(raw_l-clp_l)>0.35*max(raw_l,clp_l)+0.06,
                has_movers || emitter_moved,
            );
            if snap_jump {
                h_n=min(h_n,2.0);
            }
        }
        let base_max_n=select(select(16.0,20.0,used_virtual || curved),20.0,still);
        let max_n=select(base_max_n,min(base_max_n,6.0),emitter_moved);
        let min_a=select(select(0.06,0.05,still || curved),0.35,emitter_moved);
        if missing {
            out_n=min(h_n+0.25,max_n);
            let a_blend=max(1.0/(h_n+2.0),min_a);
            acc_rgb=mix(h_rgb,cur_rgb,a_blend);
        } else {
            out_n=min(h_n+1.0,max_n);
            let a_blend=max(1.0/out_n,min_a);
            acc_rgb=mix(h_rgb,cur_rgb,a_blend);
        }
    }

    // Output pure non-feedback temporal history to glossy_hist[wbank]; blend step-1 3x3
    // completely on cold frame 0 / fresh disocclusion so 1-SPP glossy noise never reaches Stage 2.
    let cold_mix=clamp(1.0-(out_n-1.0)/4.0,0.0,1.0);
    let rough_mix=smoothstep(0.16,0.34,rough)*0.45;
    let sp_blend=select(max(cold_mix*0.95,rough_mix),1.0,out_n<=1.5 && rough>=0.08);
    let ping_rgb=select(acc_rgb,mix(acc_rgb,spatial_rgb,sp_blend),rough>=0.07 || missing);
    return RlTemporalOut(vec4<f32>(ping_rgb,enc_t),vec4<f32>(acc_rgb,max(out_n,0.5)));
}

// Shared hit-distance- and roughness-scaled edge-aware 5x5 filter (NRD ReBLUR two-stage cascade).
// Contact reflections (lobe_px < 0.65) and exact mirrors (rough < 0.05) pass through untouched.
fn rl_spatial_filter(point:RlCompositePoint, stage:u32)->vec4<f32> {
    let a=rl_glossy.entries[point.entry*3u];
    let b=rl_glossy.entries[point.entry*3u+1u];
    let c=rl_glossy.entries[point.entry*3u+2u];
    let p=vec2<i32>(vec2<u32>(c.x&0xffffu,c.x>>16u));
    let center=textureLoad(rl_glossy_raw,p,0);
    if !(center.a>0.0) { return vec4<f32>(0.0); }

    let alpha=max(unpack2x16float(b.w&0xffffu).x,1e-4);
    let rough=sqrt(alpha);
    let hit_t=max(center.a-1.0,0.0);
    let footprint=max(unpack2x16float(a.w).x,1e-4);
    // Physical reflection lobe projection in screen pixels (NRD ReBLUR hit-distance scaling).
    let lobe_px=clamp(alpha*hit_t/footprint,0.0,16.0);
    var rgb=center.rgb;

    let min_lobe=select(0.65,1.4,stage==1u);
    if rough>=0.07 && lobe_px>=min_lobe {
        let size=vec2<i32>(textureDimensions(rl_glossy_raw));
        let id=textureLoad(rl_primary_hit,p,0).x;
        let n=rl_oct_decode(b.x);
        let o=bitcast<vec3<f32>>(a.xyz);
        // Stage 0 (rl_filter_mid_fs): dense hole-free step_px = 1 (5x5).
        // Stage 1 (rl_filter_fs): lobe-scaled step_px = 1..3 (5x5, smooth ±4..6 px bell with zero
        // lattice dots because Stage 0 already pre-filtered at step 1!).
        let step_px=select(
            1,
            select(1,select(2,3,lobe_px>=6.0 && rough>=0.20),lobe_px>=2.0 && rough>=0.14),
            stage==1u,
        );
        let rad=select(1,2,lobe_px>=1.4);
        let sigma=clamp(lobe_px*select(0.45,0.55,stage==1u),0.95,2.4);
        let inv2s2=0.5/(sigma*sigma);
        let inv_alpha=2.0/max(alpha,0.02);
        let base_plane_tol=max(0.05,1.6*f32(step_px)*footprint);
        let ndot_min=select(0.75,0.70,stage==1u);

        var sum=center.rgb;
        var ht_acc=hit_t;
        var wsum=1.0;
        for(var y=-rad;y<=rad;y+=1) {
            for(var x=-rad;x<=rad;x+=1) {
                if x==0 && y==0 { continue; }
                let q=p+vec2<i32>(x,y)*step_px;
                if any(q<vec2<i32>(0)) || any(q>=size) { continue; }
                let rq=textureLoad(rl_glossy_raw,q,0);
                if !(rq.a>0.0) { continue; }
                if textureLoad(rl_primary_hit,q,0).x!=id { continue; }
                let mq=textureLoad(rl_glossy_meta,q,0);
                let nq=rl_unpack_meta_n(mq.x);
                let ndot=dot(n,nq);
                if ndot<ndot_min { continue; }
                let aq=rl_unpack_meta_alpha(mq.x);
                let oq=bitcast<vec3<f32>>(mq.yzw);
                let delta=oq-o;
                let plane_err=abs(dot(delta,n));
                let plane_tol=base_plane_tol+0.48*length(delta)*sqrt(max(1.0-ndot*ndot,0.0));
                if plane_err>plane_tol { continue; }
                let ht_q=max(rq.a-1.0,0.0);
                let n2=ndot*ndot;
                let n4=n2*n2;
                let pr=plane_err/plane_tol;
                // NRD ReBLUR: hit_t already scales lobe_px (contact reflections bypass filtering
                // cleanly). Do NOT apply a linear |ht_q - hit_t| blocker on glossy lobes (rough >= 0.12)
                // where adjacent rays naturally hit sky vs foliage vs ground across the horizon.
                let ht_term=select(0.0,abs(log2((ht_q+0.5)/(hit_t+0.5)))*1.2,rough<0.12);
                let w=exp(-f32(x*x+y*y)*inv2s2-abs(aq-alpha)*inv_alpha-2.0*pr*pr-ht_term)*n4;
                if w<=1e-5 { continue; }
                sum+=rq.rgb*w;
                ht_acc+=ht_q*w;
                wsum+=w;
            }
        }
        rgb=sum/wsum;
        return vec4<f32>(rgb,min(ht_acc/wsum+1.0,65000.0));
    }
    return vec4<f32>(rgb,center.a);
}

// Pass 3a: Stage 0 dense 5x5 (step=1) ReBLUR filter (glossy_ping -> glossy_raw).
@fragment fn rl_filter_mid_fs(point:RlCompositePoint)->@location(0) vec4<f32> {
    return rl_spatial_filter(point,0u);
}

// Pass 3b: Stage 1 lobe-scaled 5x5 (step=1..3) ReBLUR filter + additive HDR composite.
@fragment fn rl_filter_fs(point:RlCompositePoint)->@location(0) vec4<f32> {
    let c=rl_glossy.entries[point.entry*3u+2u];
    let p=vec2<i32>(vec2<u32>(c.x&0xffffu,c.x>>16u));
    let reflectance=textureLoad(rl_reflectance,p,0);
    if !(reflectance.a>0.0) { return vec4<f32>(0.0); }
    let filtered=rl_spatial_filter(point,1u);
    if !(filtered.a>0.0) { return vec4<f32>(0.0); }
    return vec4<f32>(reflectance.a*reflectance.rgb*filtered.rgb,0.0);
}
