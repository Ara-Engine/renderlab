// GI receiver output: 48 bytes/pixel, two f32 scales and 39 snorm8 coefficients and a flag
// byte. A negative sky scale: no value; flag byte > 0.5: absolute final-gather record
// (gi_rx_absolute); flag byte > 0.875: ReSTIR DI local-light diffuse tail is also populated.
// Three vector words retain the original byte layout, with vector loads/stores.
struct GiPrepared { r0:vec4<u32>, r1:vec4<u32>, r2:vec4<u32> };
@group(0) @binding(68) var<storage,read_write> gi_prepared:array<GiPrepared>;

var<private> rl_rdi_valid:bool;
var<private> rl_rdi_irrad:vec3<f32>;
var<private> rl_rdi_dir:vec3<f32>;
var<private> rl_rdi_smooth_n:vec3<f32>;
var<private> rl_rdi_sharp:f32;

fn rdi_local_load(at:u32, n_px:u32)->vec4<u32> {
    let slot=n_px+(at/3u);
    if slot>=arrayLength(&gi_prepared) { return vec4<u32>(0u); }
    let rem=at%3u;
    if rem==0u { return gi_prepared[slot].r0; }
    if rem==1u { return gi_prepared[slot].r1; }
    return gi_prepared[slot].r2;
}
fn rdi_local_store(at:u32, n_px:u32, v:vec4<u32>) {
    let slot=n_px+(at/3u);
    if slot>=arrayLength(&gi_prepared) { return; }
    let rem=at%3u;
    if rem==0u { gi_prepared[slot].r0=v; }
    else if rem==1u { gi_prepared[slot].r1=v; }
    else { gi_prepared[slot].r2=v; }
}
fn rl_rdi_oct_dec(bits:u32)->vec3<f32> {
    let p=vec2<f32>(f32(bits&255u),f32((bits>>8u)&255u))*(2.0/254.0)-vec2<f32>(1.0);
    var n=vec3<f32>(p.x,p.y,1.0-abs(p.x)-abs(p.y));
    let t=max(-n.z,0.0);
    n.x+=select(t,-t,n.x>=0.0);
    n.y+=select(t,-t,n.y>=0.0);
    return normalize(n);
}
fn rl_rdi_hash(x:u32)->u32 {
    var h=x*0x9e3779b1u;h^=h>>16u;h*=0x85ebca6bu;h^=h>>13u;h*=0xc2b2ae35u;h^=h>>16u;return h;
}
fn rl_rdi_fade(word:u32, visibility:f32)->f32 {
    let fade=word>>24u;
    if fade==0u { return visibility; }
    return mix(1.0,visibility,f32(fade)/255.0);
}
// Replaced by shade_source_for with rl_blocked when reflections/software BVH are bound in shading.
fn rl_rdi_spec_vis(input:SurfaceInput, s:LightSample, u:vec2<f32>)->f32 {
    return light_visibility(input,s);
}
fn rl_rdi_direct_ready_impl()->bool {
    return rl_rdi_valid;
}
fn rl_rdi_direct_diffuse_impl(n:vec3<f32>)->vec3<f32> {
    if !rl_rdi_valid { return vec3<f32>(0.0); }
    let cos_s=max(dot(rl_rdi_smooth_n,rl_rdi_dir),0.12);
    let cos_m=max(dot(n,rl_rdi_dir),0.0);
    let ratio=clamp(cos_m/cos_s,0.0,2.0);
    return rl_rdi_irrad*mix(1.0,ratio,rl_rdi_sharp);
}
fn rl_rdi_direct_specular_impl(input:SurfaceInput, n:vec3<f32>, v:vec3<f32>, base:vec3<f32>, metal:f32, rough:f32)->vec3<f32> {
    if !rl_rdi_valid || !rl_term(RL_TERM_LIGHTS) { return vec3<f32>(0.0); }
    // Matte & semi-rough dielectrics (f0=0.04, rough >= 0.45) reuse the denoised ReSTIR DI
    // irradiance & dominant direction with zero extra light loop and zero shadow rays.
    if rough>=0.45 && metal<0.05 {
        let ndl=max(dot(n,rl_rdi_dir),0.15);
        return min(rl_rdi_irrad*(brdf_specular(n,v,rl_rdi_dir,base,metal,rough)/ndl),vec3<f32>(65504.0));
    }
    // Glossy & metallic surfaces: evaluate unshadowed lights exactly, trace deterministic
    // visibility for up to the 3 strongest shadowed specular highlights (zero 1-SPP RIS
    // fireflies on multi-light scenes!), and modulate the dim multi-light tail by the
    // denoised ReSTIR DI visibility ratio.
    let total=rl_light_total();
    var spec_out=vec3<f32>(0.0);
    var tail_spec=vec3<f32>(0.0);
    var unocc_diff_l=0.0;
    var top0_i=0xffffffffu; var top0_w=0.0; var top0_spec=vec3<f32>(0.0); var top0_s:LightSample;
    var top1_i=0xffffffffu; var top1_w=0.0; var top1_spec=vec3<f32>(0.0); var top1_s:LightSample;
    var top2_i=0xffffffffu; var top2_w=0.0; var top2_spec=vec3<f32>(0.0); var top2_s:LightSample;

    for(var i=0u;i<total;i+=1u) {
        let idx=rl_light_index(i);
        if idx>=lighting.count || lights[idx].kind.x==0u { continue; }
        let s=light_sample_untinted(i,input);
        let nl=dot(n,s.direction);
        if s.attenuation==0.0 || nl<=0.0 { continue; }
        let resp=brdf_specular(n,v,s.direction,base,metal,rough);
        let c=exposed_product(s.intensity,resp*s.attenuation);
        let w=dot(c,vec3<f32>(0.2126,0.7152,0.0722));
        if lights[idx].kind.w==0u || !rl_term(RL_TERM_SHADOWS) {
            if w>1e-6 { spec_out=min(spec_out+c,vec3<f32>(65504.0)); }
            continue;
        }
        let d_irrad=exposed_product(s.intensity,vec3<f32>(s.attenuation*nl));
        unocc_diff_l+=dot(d_irrad,vec3<f32>(0.2126,0.7152,0.0722));
        if w<=1e-6 { continue; }
        if w>top0_w {
            if top2_i!=0xffffffffu { tail_spec+=top2_spec; }
            top2_i=top1_i; top2_w=top1_w; top2_spec=top1_spec; top2_s=top1_s;
            top1_i=top0_i; top1_w=top0_w; top1_spec=top0_spec; top1_s=top0_s;
            top0_i=idx; top0_w=w; top0_spec=c; top0_s=s;
        } else if w>top1_w {
            if top2_i!=0xffffffffu { tail_spec+=top2_spec; }
            top2_i=top1_i; top2_w=top1_w; top2_spec=top1_spec; top2_s=top1_s;
            top1_i=idx; top1_w=w; top1_spec=c; top1_s=s;
        } else if w>top2_w {
            if top2_i!=0xffffffffu { tail_spec+=top2_spec; }
            top2_i=idx; top2_w=w; top2_spec=c; top2_s=s;
        } else {
            tail_spec+=c;
        }
    }

    // Deterministic center-of-source ray for crisp, noise-free specular highlights on glossy/metal.
    let u_center=vec2<f32>(0.0,0.0);
    if top0_i!=0xffffffffu {
        let v0=rl_rdi_spec_vis(input,top0_s,u_center);
        spec_out=min(spec_out+top0_spec*v0,vec3<f32>(65504.0));
        if top1_i!=0xffffffffu {
            if top1_w>0.03*top0_w {
                let v1=rl_rdi_spec_vis(input,top1_s,u_center);
                spec_out=min(spec_out+top1_spec*v1,vec3<f32>(65504.0));
            } else {
                tail_spec+=top1_spec;
            }
        }
        if top2_i!=0xffffffffu {
            if top2_w>0.06*top0_w && (rough<0.32 || metal>=0.5) {
                let v2=rl_rdi_spec_vis(input,top2_s,u_center);
                spec_out=min(spec_out+top2_spec*v2,vec3<f32>(65504.0));
            } else {
                tail_spec+=top2_spec;
            }
        }
    }
    if any(tail_spec>vec3<f32>(1e-6)) {
        let rdi_l=dot(max(rl_rdi_irrad,vec3<f32>(0.0)),vec3<f32>(0.2126,0.7152,0.0722));
        let vis_est=clamp(rdi_l/max(unocc_diff_l,1e-4),0.0,1.0);
        spec_out=min(spec_out+tail_spec*vis_est,vec3<f32>(65504.0));
    }
    return spec_out;
}

fn gi_pass_load(input:SurfaceInput,id:vec2<u32>,size:vec2<u32>) {
    let at=id.y*size.x+id.x;
    let a=gi_prepared[at].r0;let b=gi_prepared[at].r1;let c=gi_prepared[at].r2;
    let scales=bitcast<vec2<f32>>(a.xy);
    gi_rx_valid=scales.x>=0.0;
    let flag_w=unpack4x8snorm(c.w).w;
    gi_rx_absolute=flag_w>0.5;
    rl_rdi_valid=flag_w>0.875;
    let bounce_scale=scales.y;
    gi_rx_normal=unit_normal(gi_bin_source(gi_viewed_normal(input.receiver.world,input.receiver.geometric),input.normal));
    if rl_rdi_valid {
        let d=rdi_local_load(at,size.x*size.y);
        if d.w!=0u {
            let rg=unpack2x16float(d.x);
            let bs=unpack2x16float(d.y);
            rl_rdi_irrad=vec3<f32>(rg.x,rg.y,bs.x);
            rl_rdi_sharp=bs.y;
            rl_rdi_dir=rl_rdi_oct_dec(d.z);
            let sn=select(gi_rx_normal,unit_normal(input.normal),dot(input.normal,input.normal)>1e-12);
            rl_rdi_smooth_n=select(sn,-sn,dot(sn,gi_rx_normal)<0.0);
        } else {
            rl_rdi_valid=false;
        }
    }
    gi_rx_sky[0u]=vec3<f32>(unpack4x8snorm(a.z).x,unpack4x8snorm(a.z).y,unpack4x8snorm(a.z).z)*scales.x;
    gi_rx_sky[1u]=vec3<f32>(unpack4x8snorm(a.z).w,unpack4x8snorm(a.w).x,unpack4x8snorm(a.w).y)*scales.x;
    gi_rx_sky[2u]=vec3<f32>(unpack4x8snorm(a.w).z,unpack4x8snorm(a.w).w,unpack4x8snorm(b.x).x)*scales.x;
    gi_rx_sky[3u]=vec3<f32>(unpack4x8snorm(b.x).y,unpack4x8snorm(b.x).z,unpack4x8snorm(b.x).w)*scales.x;
    gi_rx_sky[4u]=vec3<f32>(unpack4x8snorm(b.y).x,unpack4x8snorm(b.y).y,unpack4x8snorm(b.y).z)*scales.x;
    gi_rx_sky[5u]=vec3<f32>(unpack4x8snorm(b.y).w,unpack4x8snorm(b.z).x,unpack4x8snorm(b.z).y)*scales.x;
    gi_rx_sky[6u]=vec3<f32>(unpack4x8snorm(b.z).z,unpack4x8snorm(b.z).w,unpack4x8snorm(b.w).x)*scales.x;
    gi_rx_sky[7u]=vec3<f32>(unpack4x8snorm(b.w).y,unpack4x8snorm(b.w).z,unpack4x8snorm(b.w).w)*scales.x;
    gi_rx_sky[8u]=vec3<f32>(unpack4x8snorm(c.x).x,unpack4x8snorm(c.x).y,unpack4x8snorm(c.x).z)*scales.x;
    gi_rx_bounce[0u]=vec3<f32>(unpack4x8snorm(c.x).w,unpack4x8snorm(c.y).x,unpack4x8snorm(c.y).y)*bounce_scale;
    gi_rx_bounce[1u]=vec3<f32>(unpack4x8snorm(c.y).z,unpack4x8snorm(c.y).w,unpack4x8snorm(c.z).x)*bounce_scale;
    gi_rx_bounce[2u]=vec3<f32>(unpack4x8snorm(c.z).y,unpack4x8snorm(c.z).z,unpack4x8snorm(c.z).w)*bounce_scale;
    gi_rx_bounce[3u]=vec3<f32>(unpack4x8snorm(c.w).x,unpack4x8snorm(c.w).y,unpack4x8snorm(c.w).z)*bounce_scale;
}
// ---- GI receiver compute entry ----
// The prepared lookup (gi_rx_*) as pixel `at`'s 48-byte record. Final-gather records
// (gi_rx_absolute) apply a zero-mean +/-0.5 LSB triangular dither before snorm8 packing so
// smooth per-pixel emitter gradients show zero 1/127 quantization contour bands.
// `flag_w`: 0.0 = cache, 0.75 = final gather (rgi only), 1.0 = final gather + ReSTIR DI local tail.
fn gi_rx_store_with_flag(at:u32,d:f32,flag_w:f32) {
    var sky=0.0;var bounce=0.0;
    sky=max(sky,max(max(abs(gi_rx_sky[0u]).x,abs(gi_rx_sky[0u]).y),abs(gi_rx_sky[0u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[1u]).x,abs(gi_rx_sky[1u]).y),abs(gi_rx_sky[1u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[2u]).x,abs(gi_rx_sky[2u]).y),abs(gi_rx_sky[2u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[3u]).x,abs(gi_rx_sky[3u]).y),abs(gi_rx_sky[3u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[4u]).x,abs(gi_rx_sky[4u]).y),abs(gi_rx_sky[4u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[5u]).x,abs(gi_rx_sky[5u]).y),abs(gi_rx_sky[5u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[6u]).x,abs(gi_rx_sky[6u]).y),abs(gi_rx_sky[6u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[7u]).x,abs(gi_rx_sky[7u]).y),abs(gi_rx_sky[7u]).z));
    sky=max(sky,max(max(abs(gi_rx_sky[8u]).x,abs(gi_rx_sky[8u]).y),abs(gi_rx_sky[8u]).z));
    bounce=max(bounce,max(max(abs(gi_rx_bounce[0u]).x,abs(gi_rx_bounce[0u]).y),abs(gi_rx_bounce[0u]).z));
    bounce=max(bounce,max(max(abs(gi_rx_bounce[1u]).x,abs(gi_rx_bounce[1u]).y),abs(gi_rx_bounce[1u]).z));
    bounce=max(bounce,max(max(abs(gi_rx_bounce[2u]).x,abs(gi_rx_bounce[2u]).y),abs(gi_rx_bounce[2u]).z));
    bounce=max(bounce,max(max(abs(gi_rx_bounce[3u]).x,abs(gi_rx_bounce[3u]).y),abs(gi_rx_bounce[3u]).z));
    let ss=max(sky,1e-30);let bs=max(bounce,1e-30);
    let dv=vec4<f32>(d);
    let q0=pack4x8snorm(vec4<f32>(gi_rx_sky[0u].x,gi_rx_sky[0u].y,gi_rx_sky[0u].z,gi_rx_sky[1u].x)/vec4<f32>(ss)+dv);
    let q1=pack4x8snorm(vec4<f32>(gi_rx_sky[1u].y,gi_rx_sky[1u].z,gi_rx_sky[2u].x,gi_rx_sky[2u].y)/vec4<f32>(ss)+dv);
    let q2=pack4x8snorm(vec4<f32>(gi_rx_sky[2u].z,gi_rx_sky[3u].x,gi_rx_sky[3u].y,gi_rx_sky[3u].z)/vec4<f32>(ss)+dv);
    let q3=pack4x8snorm(vec4<f32>(gi_rx_sky[4u].x,gi_rx_sky[4u].y,gi_rx_sky[4u].z,gi_rx_sky[5u].x)/vec4<f32>(ss)+dv);
    let q4=pack4x8snorm(vec4<f32>(gi_rx_sky[5u].y,gi_rx_sky[5u].z,gi_rx_sky[6u].x,gi_rx_sky[6u].y)/vec4<f32>(ss)+dv);
    let q5=pack4x8snorm(vec4<f32>(gi_rx_sky[6u].z,gi_rx_sky[7u].x,gi_rx_sky[7u].y,gi_rx_sky[7u].z)/vec4<f32>(ss)+dv);
    let q6=pack4x8snorm(vec4<f32>(gi_rx_sky[8u].x/ss,gi_rx_sky[8u].y/ss,gi_rx_sky[8u].z/ss,gi_rx_bounce[0u].x/bs)+dv);
    let q7=pack4x8snorm(vec4<f32>(gi_rx_bounce[0u].y,gi_rx_bounce[0u].z,gi_rx_bounce[1u].x,gi_rx_bounce[1u].y)/vec4<f32>(bs)+dv);
    let q8=pack4x8snorm(vec4<f32>(gi_rx_bounce[1u].z,gi_rx_bounce[2u].x,gi_rx_bounce[2u].y,gi_rx_bounce[2u].z)/vec4<f32>(bs)+dv);
    let q9=pack4x8snorm(vec4<f32>(gi_rx_bounce[3u].x/bs+d,gi_rx_bounce[3u].y/bs+d,gi_rx_bounce[3u].z/bs+d,flag_w));
    gi_prepared[at].r0=vec4<u32>(bitcast<vec2<u32>>(vec2<f32>(select(-1.0,sky,gi_rx_valid),bounce)),q0,q1);
    gi_prepared[at].r1=vec4<u32>(q2,q3,q4,q5);
    gi_prepared[at].r2=vec4<u32>(q6,q7,q8,q9);
}
fn gi_rx_store_with_dither(at:u32,d:f32) {
    gi_rx_store_with_flag(at,d,select(0.0,0.75,gi_rx_absolute));
}
fn gi_rx_store_at(at:u32) {
    gi_rx_store_with_dither(at,0.0);
}
@compute @workgroup_size(8,4) fn gi_receiver_pass(@builtin(global_invocation_id) grid:vec3<u32>) {
    let id=grid.xy+primary_region.xy;
    let size=textureDimensions(primary_hit);
    if any(id>=size) || any(id>=primary_region.zw) {return;}
    if textureLoad(primary_tiles,id/PRIMARY_TILE,0).x==0u {return;}
    let record=textureLoad(primary_hit,vec2<i32>(id),0);
    if record.x==0u {return;}
    let hit=primary_decode(record);
    let a=primary_input(hit.batch,hit.ia,hit.placement);
    let b=primary_input(hit.batch,hit.ib,hit.placement);
    let c=primary_input(hit.batch,hit.ic,hit.placement);
    let w=vec3<f32>(1.0-hit.bary.x-hit.bary.y,hit.bary);
    var input:SurfaceInput;
    input.receiver.world=world_position(receiver_point(a.position,b.position,c.position,w),hit.placement).xyz;
    input.receiver.geometric=primary_geometric(a.position,b.position,c.position,hit.placement);
    input.normal=vertex_output(a).normal*w.x+vertex_output(b).normal*w.y+vertex_output(c).normal*w.z;
    gi_prepare(input);
    gi_rx_store_at(id.y*size.x+id.x);
}

// ---- shared final-gather helpers for ReSTIR GI (restir_gi.wgsl) & ReSTIR DI (restir_di.wgsl) ----
const FG_NON_RT:bool=false;
fn fg_write_bank()->u32 { return fg_state[2]&1u; }
fn fg_read_bank()->u32 { return 1u-(fg_state[2]&1u); }

fn fg_hash(x:u32)->u32 {
    var h=x*0x9e3779b1u;h^=h>>16u;h*=0x85ebca6bu;h^=h>>13u;h*=0xc2b2ae35u;h^=h>>16u;return h;
}
// Hierarchical 3-level Owen-XOR Graeco-Latin doubly-stratified 2D blue-noise tile (64x64 period).
fn fg_rand4(id:vec2<u32>,frame:u32)->vec4<f32> {
    let gl=array<u32,16>(0u,14u,9u,7u,11u,5u,2u,12u,13u,3u,4u,10u,6u,8u,15u,1u);
    let p=(id.x&3u)|((id.y&3u)<<2u);
    let g=gl[p];
    let g2=gl[((id.x^2u)&3u)|(((id.y^1u)&3u)<<2u)];
    let tx=id.x>>2u;
    let ty=id.y>>2u;
    let t1=gl[(tx&3u)|((ty&3u)<<2u)];
    let t2=gl[((tx>>2u)&3u)|(((ty>>2u)&3u)<<2u)];
    let vdc16=array<u32,16>(0u,8u,4u,12u,2u,10u,6u,14u,1u,9u,5u,13u,3u,11u,7u,15u);
    let b0=frame&1u;
    let b1=(frame>>1u)&1u;
    let b2=(frame>>2u)&1u;
    let b3=(frame>>3u)&1u;
    let b4=(frame>>4u)&1u;
    let fx=((b1<<1u)|(b2^b4))^(t1&3u)^(t2&3u);
    let fy=(((b0^b1)<<1u)|(b3^b2))^((t1>>2u)&3u)^((t2>>2u)&3u);
    let cx=(g&3u)^fx;
    let cy=((g>>2u)&3u)^fy;
    let ph=fg_hash((id.x*0x9e3779b1u)^(id.y*0x85ebca6bu)^0x68bc21ebu);
    let ph2=fg_hash(ph^0x02e5be93u);
    let ph3=fg_hash(ph2^0xd3a2646cu);
    let ph4=fg_hash(ph3^0x94d049bbu);
    let f=f32(frame&1023u);
    let jx=fract(f32(ph&0xffffu)*(1.0/65536.0)+0.754877666*f);
    let jy=fract(f32(ph2&0xffffu)*(1.0/65536.0)+0.569840296*f);
    let u1=(f32(cx)+jx)*0.25;
    let u2=(f32(cy)+jy)*0.25;
    let o0=(((g2&3u)+(((g2>>2u)&3u)<<2u))^t1^t2)&15u;
    let s_u0=vdc16[frame&15u]^o0;
    let j0=fract(f32(ph3&0xffffu)*(1.0/65536.0)+0.6180339887*f);
    let u0=(f32(s_u0)+j0)*(1.0/16.0);
    let o3=((((g2>>2u)&3u)+((g2&3u)<<2u))^t1^t2)&15u;
    let s_u3=vdc16[((frame^(frame>>2u))^(b4<<3u))&15u]^o3;
    let j3=fract(f32(ph4&0xffffu)*(1.0/65536.0)+0.3819660113*f);
    let u3=(f32(s_u3)+j3)*(1.0/16.0);
    return vec4<f32>(u0,u1,u2,u3);
}

struct FgSurface { world:vec3<f32>, smooth_world:vec3<f32>, prev_world:vec3<f32>, normal:vec3<f32>, shading:vec3<f32>, epsilon:f32, placement:u32, moved:bool, skinned:bool };
fn fg_surface(id:vec2<u32>,size:vec2<u32>)->FgSurface { return fg_surface_at(id,size,true); }
fn fg_surface_at(id:vec2<u32>,size:vec2<u32>,shading:bool)->FgSurface {
    var s:FgSurface;
    if any(id>=size) || any(id>=primary_region.zw) || any(id<primary_region.xy) {return s;}
    if textureLoad(primary_tiles,id/PRIMARY_TILE,0).x==0u {return s;}
    let record=textureLoad(primary_hit,vec2<i32>(id),0);
    if record.x==0u {return s;}
    let hit=primary_decode(record);
    let a=primary_input(hit.batch,hit.ia,hit.placement);
    let b=primary_input(hit.batch,hit.ib,hit.placement);
    let c=primary_input(hit.batch,hit.ic,hit.placement);
    let w=vec3<f32>(1.0-hit.bary.x-hit.bary.y,hit.bary);
    let local_p=receiver_point(a.position,b.position,c.position,w);
    s.world=world_position(local_p,hit.placement).xyz;
    s.smooth_world=s.world;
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
    s.skinned=batch_skinned(primary_batch_info(hit.batch));
    s.moved=rigid_moved || s.skinned;
    let g=unit_normal(primary_geometric(a.position,b.position,c.position,hit.placement));
    s.normal=select(-g,g,dot(g,lighting.eye-s.world)>=0.0);
    s.shading=s.normal;
    if shading {
        let va=vertex_output(a).normal;
        let vb=vertex_output(b).normal;
        let vc=vertex_output(c).normal;
        let n=va*w.x+vb*w.y+vc*w.z;
        s.shading=select(s.normal,unit_normal(n),dot(n,n)>1e-12);
        if dot(s.shading,s.normal)<0.0 {s.shading=-s.shading;}
        // Chiang 2019 convex smooth-surface sagitta lift (identical to primary_shadow_terminator;
        // zero on flat and concave triangles) so GI rays on curved/beveled limbs never self-hit.
        if dot(va,va)>1e-8 && dot(vb,vb)>1e-8 && dot(vc,vc)>1e-8 {
            var na=unit_normal(va); if dot(na,s.normal)<0.0 {na=-na;}
            var nb=unit_normal(vb); if dot(nb,s.normal)<0.0 {nb=-nb;}
            var nc=unit_normal(vc); if dot(nc,s.normal)<0.0 {nc=-nc;}
            if min(dot(na,s.normal),min(dot(nb,s.normal),dot(nc,s.normal)))>0.20 {
                let pa=world_position(a.position,hit.placement).xyz;
                let pb=world_position(b.position,hit.placement).xyz;
                let pc=world_position(c.position,hit.placement).xyz;
                let min_curve=min(min(dot(pb-pa,na),dot(pc-pa,na)),min(min(dot(pa-pb,nb),dot(pc-pb,nb)),min(dot(pa-pc,nc),dot(pb-pc,nc))));
                if min_curve<-1e-6 {
                    let da=min(dot(s.world-pa,na),0.0);
                    let db=min(dot(s.world-pb,nb),0.0);
                    let dc=min(dot(s.world-pc,nc),0.0);
                    let lift_raw=-0.5*(da*na*w.x+db*nb*w.y+dc*nc*w.z);
                    if dot(lift_raw,s.normal)>0.0 { s.smooth_world=s.world+lift_raw; }
                }
            }
        }
    }
    s.epsilon=primary_epsilon(array<vec3<f32>,3>(a.position,b.position,c.position),hit.placement);
    s.placement=record.x;
    return s;
}
fn fg_basis(n:vec3<f32>)->mat3x3<f32> {
    let s=select(-1.0,1.0,n.z>=0.0);
    let a=-1.0/(s+n.z);let b=n.x*n.y*a;
    return mat3x3<f32>(vec3<f32>(1.0+s*n.x*n.x*a,s*b,-s*n.x),vec3<f32>(b,s+n.y*n.y*a,-n.y),n);
}
fn fg_luminance(c:vec3<f32>)->f32 { return dot(c,vec3<f32>(0.2126,0.7152,0.0722)); }

// Shared Group 2 header bindings for ReSTIR GI (34, 35) and ReSTIR DI (32, 33):
@group(2) @binding(30) var<storage,read_write> fg_requests:array<atomic<u32>>;
@group(2) @binding(31) var<storage,read_write> fg_state:array<u32>;

const FG_REQUESTS_MAX:u32=16384u;
const FG_SEEN:u32=4u+4u*FG_REQUESTS_MAX;
fn fg_touch(slot:u32) {
    if slot==0xffffffffu { return; }
    let w=FG_SEEN+(slot>>5u);
    if w<arrayLength(&fg_requests) { atomicOr(&fg_requests[w],1u<<(slot&31u)); }
}

// Header words in fg_state:
//   0: flags (bit 0: recently_changed; bit 1: emitter_moved; bit 2: unused; bit 3: camera_still;
//             bit 4: direct_allowed; bit 5: global_relight; bit 6: local_lights_changed; bit 7: rdi_has_local)
//   1: gather_frame
//   2: bank parity (0 or 1; write_bank = parity, read_bank = 1 - parity)
//   3: has_prev (1 when words 4..40 hold valid previous-frame unjittered camera state)
//   4..20: previous unjittered view-projection mat4x4<f32>
//   20..36: previous jittered inverse view-projection mat4x4<f32>
//   36..39: previous eye xyz
//   39: previous pixel angle (radians)
//   40: GPU-persistent previous estimator mode
//   41: previous frame exposure (f32 bits)
//   42..46: per-light moved/geometry-changed bitmask (up to 128 lights)
const FG_STATE_HEAD:u32=46u;
fn fg_recently_changed()->bool { return (fg_state[0]&1u)!=0u; }
fn fg_emitter_moved()->bool { return (fg_state[0]&2u)!=0u; }
fn fg_camera_still()->bool { return (fg_state[0]&8u)!=0u; }
fn fg_direct_allowed()->bool { return (fg_state[0]&16u)!=0u; }
fn fg_global_relight()->bool { return (fg_state[0]&32u)!=0u; }
fn fg_frame()->u32 { return fg_state[1]; }
fn fg_previous_vp()->mat4x4<f32> {
    return mat4x4<f32>(
        vec4<f32>(bitcast<f32>(fg_state[4]),bitcast<f32>(fg_state[5]),bitcast<f32>(fg_state[6]),bitcast<f32>(fg_state[7])),
        vec4<f32>(bitcast<f32>(fg_state[8]),bitcast<f32>(fg_state[9]),bitcast<f32>(fg_state[10]),bitcast<f32>(fg_state[11])),
        vec4<f32>(bitcast<f32>(fg_state[12]),bitcast<f32>(fg_state[13]),bitcast<f32>(fg_state[14]),bitcast<f32>(fg_state[15])),
        vec4<f32>(bitcast<f32>(fg_state[16]),bitcast<f32>(fg_state[17]),bitcast<f32>(fg_state[18]),bitcast<f32>(fg_state[19])),
    );
}
fn fg_previous_inv()->mat4x4<f32> {
    return mat4x4<f32>(
        vec4<f32>(bitcast<f32>(fg_state[20]),bitcast<f32>(fg_state[21]),bitcast<f32>(fg_state[22]),bitcast<f32>(fg_state[23])),
        vec4<f32>(bitcast<f32>(fg_state[24]),bitcast<f32>(fg_state[25]),bitcast<f32>(fg_state[26]),bitcast<f32>(fg_state[27])),
        vec4<f32>(bitcast<f32>(fg_state[28]),bitcast<f32>(fg_state[29]),bitcast<f32>(fg_state[30]),bitcast<f32>(fg_state[31])),
        vec4<f32>(bitcast<f32>(fg_state[32]),bitcast<f32>(fg_state[33]),bitcast<f32>(fg_state[34]),bitcast<f32>(fg_state[35])),
    );
}
fn fg_previous_eye()->vec3<f32> {
    return vec3<f32>(bitcast<f32>(fg_state[36]),bitcast<f32>(fg_state[37]),bitcast<f32>(fg_state[38]));
}
fn fg_previous_pixel_angle()->f32 { return max(bitcast<f32>(fg_state[39]),1e-6); }

// World-position reconstruction from a stored linear ray distance for current and previous frames.
fn fg_world_from_inv(p:vec2<u32>,size:vec2<u32>,dist:f32,inv:mat4x4<f32>)->vec3<f32> {
    let ndc=fma((vec2<f32>(p)+vec2<f32>(0.5))/vec2<f32>(size),vec2<f32>(2.0,-2.0),vec2<f32>(-1.0,1.0));
    let xy=fma(inv[0],vec4<f32>(ndc.x),inv[1]*ndc.y);
    let a=xy+inv[2]+inv[3];
    let b=xy+inv[3];
    let near=a.xyz/a.w;
    let far=b.xyz/b.w;
    return near+normalize(far-near)*dist;
}
fn fg_world_at(p:vec2<u32>,size:vec2<u32>,dist:f32)->vec3<f32> {
    return fg_world_from_inv(p,size,dist,primary_frame.inverse);
}

// Projects a world point into previous-frame pixel coordinates (z > 0 when inside the screen).
fn fg_reproject_pixel(world:vec3<f32>,size:vec2<u32>)->vec3<f32> {
    if fg_state[3]==0u {return vec3<f32>(0.0,0.0,-1.0);}
    let clip=fg_previous_vp()*vec4<f32>(world,1.0);
    if clip.w<=1e-6 {return vec3<f32>(0.0,0.0,-1.0);}
    let ndc=clip.xy/clip.w;
    if any(abs(ndc)>vec2<f32>(1.0)) {return vec3<f32>(0.0,0.0,-1.0);}
    let uv=vec2<f32>(ndc.x*0.5+0.5,0.5-ndc.y*0.5);
    return vec3<f32>(uv*vec2<f32>(size),1.0);
}

// Backface culling for closed multi-triangle emitters (boxes/bulbs/cylinders): double-sided thin
// sheets or 1-2 triangle quads emit from both sides, while single-sided materials and multi-tri
// solids emit only from front-facing triangles (e1,e2 normalized by gi_emitters_build).
fn fg_emitter_faces(r:u32,a:vec3<f32>,e1:vec3<f32>,e2:vec3<f32>,q:vec3<f32>)->bool {
    let batch=gi_word(r+12u);
    let place=gi_word(r+13u);
    let tris=batch_triangles(primary_batch_info(batch));
    let flags=primary_placements[place];
    let single_sided=(flags&0x40000000u)!=0u;
    let thin=(flags&0x20000000u)!=0u;
    if !single_sided && (thin || tris<=2u) {return true;}
    return dot(cross(e1,e2),q-a)>0.0;
}

// Exact horizon-clipped uniform sampling on triangle (a, a+e1, a+e2) above receiver plane (q, n).
struct FgClipSample { pos:vec3<f32>, area:f32 };
fn fg_sample_clipped_tri(q:vec3<f32>,n:vec3<f32>,a:vec3<f32>,e1:vec3<f32>,e2:vec3<f32>,u:vec3<f32>)->FgClipSample {
    let v0=a-q;let v1=a+e1-q;let v2=a+e2-q;
    let h0=dot(v0,n);let h1=dot(v1,n);let h2=dot(v2,n);
    if h0<=0.0 && h1<=0.0 && h2<=0.0 { return FgClipSample(a,0.0); }
    var p:array<vec3<f32>,4>;
    var m=0u;
    if h0>0.0 { p[m]=v0; m+=1u; }
    if (h0>0.0)!=(h1>0.0) { p[m]=v0+(v1-v0)*(h0/(h0-h1)); m+=1u; }
    if h1>0.0 { p[m]=v1; m+=1u; }
    if (h1>0.0)!=(h2>0.0) { p[m]=v1+(v2-v1)*(h1/(h1-h2)); m+=1u; }
    if h2>0.0 { p[m]=v2; m+=1u; }
    if (h2>0.0)!=(h0>0.0) { p[m]=v2+(v0-v2)*(h2/(h2-h0)); m+=1u; }
    if m<3u { return FgClipSample(a,0.0); }
    let a0=0.5*length(cross(p[1]-p[0],p[2]-p[0]));
    var a1=0.0;
    if m==4u { a1=0.5*length(cross(p[2]-p[0],p[3]-p[0])); }
    let total=a0+a1;
    if total<=1e-10 { return FgClipSample(a,0.0); }
    var r1=u.x;var r2=u.y;
    if r1+r2>1.0 { r1=1.0-r1; r2=1.0-r2; }
    var rel=p[0]+(p[1]-p[0])*r1+(p[2]-p[0])*r2;
    if m==4u && u.z*total>a0 {
        rel=p[0]+(p[2]-p[0])*r1+(p[3]-p[0])*r2;
    }
    return FgClipSample(q+rel,total);
}

// ReSTIR DI handles ALL listed emissive triangles when direct_allowed is set (no 64-tri cap).
fn fg_direct_emitters()->bool {
    return fg_direct_allowed() && gi_word(GI_H_EMITTER_COUNT)>0u;
}
