//! Slice 4 (docs/design-core-pipeline.md): Unified 1-SPP SIGMA Penumbra-Aware Sun Shadow
//! denoiser shared by both HardwareRt (1-SPP closest-hit ray pass) and NonRt (1D DDA clipmap
//! ray march in `virtual_shadow_disk.wgsl`).
//!
//! Patent note (per AGENTS.md): penumbra-aware spatiotemporal shadow denoising follows the
//! published NRD SIGMA architecture (Zhdan 2020 / NVIDIA Real-Time Denoisers, US 11,488,337).
use super::*;
use crate::pipeline_compilation::PipelineDevice;

/// WGSL `SigmaFrame` byte size (10 vec4s = 160 bytes).
const SIGMA_FRAME_BYTES: u64 = 160;

/// Opt-in 1-SPP SIGMA sun shadow denoiser (`RENDERLAB_SUN_SIGMA=1`).
/// Default off: HardwareRt uses `primary_vb_sun` (stratified R2 + history/held tiles) and
/// NonRt uses 64-bit deterministic `vd_lookup` so thin casters (fingers, foliage) stay sharp
/// and noise-free during camera and character motion.
pub(crate) fn enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("RENDERLAB_SUN_SIGMA").is_ok_and(|v| v == "1"))
}

/// Per-view ping-pong targets and temporal history for SIGMA sun shadow denoising.
pub(in crate::renderer) struct SunSigmaTargets {
    pub size: [u32; 2],
    pub ping: Depth,
    pub pong: Depth,
    pub hist: [Depth; 2],
    pub geom_meta: [Depth; 2],
    pub frame: Buffer,
    pub hist_frame: u32,
    pub previous_vp: Option<glam::Mat4>,
    pub previous_unjittered_vp: Option<glam::Mat4>,
    pub previous_eye: glam::Vec3,
    pub previous_sun: Option<(glam::Vec3, f32)>,
}

/// Compiled pipelines and bind group layouts for SIGMA (cloned across views in `PrimaryState::fork`).
#[derive(Clone)]
pub(in crate::renderer) struct SunSigmaKit {
    rt_layout: Option<Owned<wgpu::BindGroupLayout>>,
    rt_pipeline: Option<Owned<wgpu::ComputePipeline>>,
    temporal_layout: Owned<wgpu::BindGroupLayout>,
    temporal_pipeline: Owned<wgpu::ComputePipeline>,
    filter1_layout: Owned<wgpu::BindGroupLayout>,
    filter1_pipeline: Owned<wgpu::ComputePipeline>,
    filter2_layout: Owned<wgpu::BindGroupLayout>,
    filter2_pipeline: Owned<wgpu::ComputePipeline>,
}

fn sigma_rt_source() -> String {
    crate::shadows::with_shadow_caster_mask(include_str!("../shaders/sun_sigma_rt.wgsl"))
}

impl SunSigmaKit {
    pub fn new(device: &PipelineDevice, ledger: &Ledger) -> Self {
        use wgpu::TextureFormat as F;
        let tex_f = |binding| texture(binding, wgpu::TextureSampleType::Float { filterable: false });
        let tex_u = |binding| texture(binding, wgpu::TextureSampleType::Uint);
        let group = |label, entries: &[wgpu::BindGroupLayoutEntry]| {
            ledger.own(
                device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                    label: Some(label),
                    entries,
                }),
                ResourceKind::BindGroupLayout,
            )
        };
        let pipe_layout = |label, bgl: &wgpu::BindGroupLayout| {
            ledger.own(
                device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                    label: Some(label),
                    bind_group_layouts: &[Some(bgl)],
                    immediate_size: 0,
                }),
                ResourceKind::PipelineLayout,
            )
        };
        let make_compute = |label, pl: &wgpu::PipelineLayout, module: &wgpu::ShaderModule, entry| {
            ledger.own(
                device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                    label: Some(label),
                    layout: Some(pl),
                    module,
                    entry_point: Some(entry),
                    compilation_options: Default::default(),
                    cache: None,
                }),
                ResourceKind::ComputePipeline,
            )
        };

        let (rt_layout, rt_pipeline) = if device
            .features()
            .contains(wgpu::Features::EXPERIMENTAL_RAY_QUERY)
        {
            let bgl = group(
                "sun sigma RT sample",
                &[
                    uniform(0, SIGMA_FRAME_BYTES),
                    scene(1),
                    tex_f(2),
                    tex_f(3),
                    tex_u(4),
                    tex_u(5),
                    image(6, F::R32Uint),
                ],
            );
            let pl = pipe_layout("sun sigma RT sample ABI", &bgl);
            let module = ledger.own(
                device.create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                    label: Some("sun sigma RT sample"),
                    source: wgpu::ShaderSource::Wgsl(sigma_rt_source().into()),
                }),
                ResourceKind::ShaderModule,
            );
            let pipe = make_compute("sigma_rt_sample", &pl, &module, "sigma_rt_sample");
            (Some(bgl), Some(pipe))
        } else {
            (None, None)
        };

        let temporal_layout = group(
            "sun sigma temporal",
            &[
                uniform(0, SIGMA_FRAME_BYTES),
                tex_f(1),
                tex_f(2),
                tex_u(3),
                tex_u(5),
                tex_f(6),
                tex_u(7),
                image(8, F::Rgba16Float),
                image(9, F::R32Uint),
                image(10, F::Rgba16Float),
            ],
        );
        let filter1_layout = group(
            "sun sigma filter 1",
            &[
                uniform(0, SIGMA_FRAME_BYTES),
                tex_f(1),
                tex_f(2),
                tex_f(11),
                image(12, F::Rgba16Float),
            ],
        );
        let filter2_layout = group(
            "sun sigma filter 2",
            &[
                uniform(0, SIGMA_FRAME_BYTES),
                tex_f(1),
                tex_f(2),
                tex_f(11),
                image(13, F::R32Uint),
            ],
        );

        let temporal_pl = pipe_layout("sun sigma temporal ABI", &temporal_layout);
        let filter1_pl = pipe_layout("sun sigma filter 1 ABI", &filter1_layout);
        let filter2_pl = pipe_layout("sun sigma filter 2 ABI", &filter2_layout);

        let denoise_module = ledger.own(
            device.create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("sun sigma denoise"),
                source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/sun_sigma.wgsl").into()),
            }),
            ResourceKind::ShaderModule,
        );
        let temporal_pipeline =
            make_compute("sigma_temporal", &temporal_pl, &denoise_module, "sigma_temporal");
        let filter1_pipeline =
            make_compute("sigma_filter_1", &filter1_pl, &denoise_module, "sigma_filter_1");
        let filter2_pipeline =
            make_compute("sigma_filter_2", &filter2_pl, &denoise_module, "sigma_filter_2");

        Self {
            rt_layout,
            rt_pipeline,
            temporal_layout,
            temporal_pipeline,
            filter1_layout,
            filter1_pipeline,
            filter2_layout,
            filter2_pipeline,
        }
    }
}

impl Renderer {
    pub(super) fn sun_sigma_targets(&self, size: wgpu::Extent3d) -> SunSigmaTargets {
        let make = |label, format: wgpu::TextureFormat, bpp: u64| {
            let texture = self.ledger.own(
                self.device.create_texture(&wgpu::TextureDescriptor {
                    label: Some(label),
                    size: wgpu::Extent3d {
                        width: size.width,
                        height: size.height,
                        depth_or_array_layers: 1,
                    },
                    mip_level_count: 1,
                    sample_count: 1,
                    dimension: wgpu::TextureDimension::D2,
                    format,
                    usage: wgpu::TextureUsages::STORAGE_BINDING
                        | wgpu::TextureUsages::TEXTURE_BINDING,
                    view_formats: &[],
                }),
                ResourceKind::Texture,
            );
            let view = self.ledger.own(
                texture.create_view(&Default::default()),
                ResourceKind::TextureView,
            );
            Depth {
                texture,
                view,
                _allocation: self.ledger.allocate(
                    AllocationKind::Target,
                    u64::from(size.width) * u64::from(size.height) * bpp,
                ),
            }
        };
        SunSigmaTargets {
            size: [size.width, size.height],
            ping: make("sun sigma ping", wgpu::TextureFormat::Rgba16Float, 8),
            pong: make("sun sigma pong", wgpu::TextureFormat::Rgba16Float, 8),
            hist: [
                make("sun sigma hist 0", wgpu::TextureFormat::Rgba16Float, 8),
                make("sun sigma hist 1", wgpu::TextureFormat::Rgba16Float, 8),
            ],
            geom_meta: [
                make("sun sigma meta 0", wgpu::TextureFormat::R32Uint, 4),
                make("sun sigma meta 1", wgpu::TextureFormat::R32Uint, 4),
            ],
            frame: Buffer::new(
                self,
                "sun sigma frame uniform",
                SIGMA_FRAME_BYTES,
                wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            ),
            hist_frame: 0,
            previous_vp: None,
            previous_unjittered_vp: None,
            previous_eye: glam::Vec3::ZERO,
            previous_sun: None,
        }
    }

    /// Uploads the 160-byte `SigmaFrame` uniform for this frame before `visibility`/`sun_shadow`.
    pub(crate) fn write_sun_sigma_frame(&mut self, camera: &Camera) {
        if !enabled() {
            return;
        }
        let reset = self
            .view
            .reconstruction_state
            .as_ref()
            .is_some_and(|s| s.plan.reset);
        let disk_angle = self.view.shadows.settings.directional_disk_angle.max(0.0);
        let sun_slope = disk_angle.tan().max(1e-5);
        let has_sun_request = matches!(
            self.view.shadows.settings.requests.first(),
            Some(crate::ShadowRequest::Directional { split_ends }) if !split_ends.is_empty()
        );
        let (sun_dir, sun_enabled) = match self.lighting.source_lights.first().copied() {
            Some(crate::Light::Directional { travel, lux })
                if has_sun_request && lux.into_iter().fold(0.0f32, f32::max) > 0.0 =>
            {
                let d = -glam::Vec3::from(travel).normalize_or_zero();
                if d.length_squared() > 0.5 {
                    (d, 1.0f32)
                } else {
                    (glam::Vec3::Y, 0.0f32)
                }
            }
            _ => (glam::Vec3::Y, 0.0f32),
        };
        let up = if sun_dir.y.abs() < 0.999 {
            glam::Vec3::Y
        } else {
            glam::Vec3::X
        };
        let sun_u = up.cross(sun_dir).normalize();
        let sun_v = sun_dir.cross(sun_u).normalize();

        let has_movers = self.gi.recently_changed();
        let Some(sigma) = self
            .view
            .primary
            .as_mut()
            .and_then(|s| s.targets.as_mut())
            .and_then(|t| t.sun_sigma.as_mut())
        else {
            return;
        };

        let [w, h] = sigma.size;
        let current_vp = camera.matrix(w, h);
        let current_unjittered_vp = camera.unjittered().matrix(w, h);
        let current_eye = camera.view().inverse().w_axis.truncate();
        let pixel_angle = 2.0 * (camera.fov_y() * 0.5).tan() / (h.max(1) as f32);

        let sun_turned = sigma.previous_sun.is_some_and(|(prev_dir, prev_slope)| {
            prev_dir.dot(sun_dir) < 0.999_999 || (prev_slope - sun_slope).abs() > 1e-4
        });
        let prev_valid = sigma.previous_vp.is_some() && !reset && !sun_turned;
        let camera_still = prev_valid
            && sigma.previous_unjittered_vp.is_some_and(|p| {
                p.to_cols_array()
                    .iter()
                    .zip(current_unjittered_vp.to_cols_array())
                    .all(|(&a, b)| (a - b).abs() <= 1e-6)
            });

        let prev_vp = sigma.previous_vp.unwrap_or(current_vp);
        let prev_eye = if prev_valid {
            sigma.previous_eye
        } else {
            current_eye
        };
        sigma.hist_frame = sigma.hist_frame.wrapping_add(1);

        let mut words = [0u32; 40];
        for (i, f) in prev_vp.to_cols_array().iter().enumerate() {
            words[i] = f.to_bits();
        }
        // eye_ang
        words[16] = current_eye.x.to_bits();
        words[17] = current_eye.y.to_bits();
        words[18] = current_eye.z.to_bits();
        words[19] = pixel_angle.to_bits();
        // sun_slope
        words[20] = sun_dir.x.to_bits();
        words[21] = sun_dir.y.to_bits();
        words[22] = sun_dir.z.to_bits();
        words[23] = sun_slope.to_bits();
        // sun_u
        words[24] = sun_u.x.to_bits();
        words[25] = sun_u.y.to_bits();
        words[26] = sun_u.z.to_bits();
        words[27] = sun_enabled.to_bits();
        // sun_v (w = max ray distance in metres)
        words[28] = sun_v.x.to_bits();
        words[29] = sun_v.y.to_bits();
        words[30] = sun_v.z.to_bits();
        words[31] = 2000.0f32.to_bits();
        // prev_eye
        words[32] = prev_eye.x.to_bits();
        words[33] = prev_eye.y.to_bits();
        words[34] = prev_eye.z.to_bits();
        words[35] = 0.0f32.to_bits();
        // flags
        words[36] = sigma.hist_frame;
        words[37] = u32::from(prev_valid);
        words[38] = u32::from(camera_still) | (u32::from(has_movers) << 1);
        words[39] = u32::from(reset || sun_turned);

        let bytes: Vec<u8> = words.iter().flat_map(|w| w.to_ne_bytes()).collect();
        self.queue.write_buffer(&sigma.frame.value, 0, &bytes);

        sigma.previous_vp = Some(current_vp);
        sigma.previous_unjittered_vp = Some(current_unjittered_vp);
        sigma.previous_eye = current_eye;
        sigma.previous_sun = Some((sun_dir, sun_slope));
    }

    /// Encodes the 3 shared SIGMA denoise compute passes (`sigma_temporal` -> `sigma_filter_1`
    /// -> `sigma_filter_2`), transforming packed `(vis, pen_world)` in `fresh.visibility` into
    /// clean `0..=256` sun visibility counts in `fresh.visibility`.
    pub(crate) fn encode_sun_sigma_denoise(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        end_timestamp: Option<wgpu::ComputePassTimestampWrites<'_>>,
    ) -> bool {
        let Some(state) = self.view.primary.as_ref() else {
            return false;
        };
        let (Some(kit), Some(t), Some(fresh)) = (
            state.sun_sigma.as_ref(),
            state.targets.as_ref(),
            self.view.fresh.as_ref().and_then(|f| f.targets.as_ref()),
        ) else {
            return false;
        };
        let Some(sigma) = t.sun_sigma.as_ref() else {
            return false;
        };
        let [w, h] = sigma.size;
        let gx = w.div_ceil(8);
        let gy = h.div_ceil(8);
        let wbank = (sigma.hist_frame & 1) as usize;
        let rbank = 1 - wbank;

        let temporal_group = self.groups.get(
            &self.device,
            &wgpu::BindGroupDescriptor {
                label: Some("sun sigma temporal"),
                layout: &kit.temporal_layout,
                entries: &[
                    wgpu::BindGroupEntry {
                        binding: 0,
                        resource: sigma.frame.value.as_entire_binding(),
                    },
                    wgpu::BindGroupEntry {
                        binding: 1,
                        resource: wgpu::BindingResource::TextureView(&fresh.world.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 2,
                        resource: wgpu::BindingResource::TextureView(&fresh.normal.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 3,
                        resource: wgpu::BindingResource::TextureView(&t.hit.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 5,
                        resource: wgpu::BindingResource::TextureView(&fresh.visibility.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 6,
                        resource: wgpu::BindingResource::TextureView(&sigma.hist[rbank].view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 7,
                        resource: wgpu::BindingResource::TextureView(&sigma.geom_meta[rbank].view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 8,
                        resource: wgpu::BindingResource::TextureView(&sigma.hist[wbank].view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 9,
                        resource: wgpu::BindingResource::TextureView(&sigma.geom_meta[wbank].view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 10,
                        resource: wgpu::BindingResource::TextureView(&sigma.ping.view),
                    },
                ],
            },
        );
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("sun sigma temporal"),
                timestamp_writes: None,
            });
            pass.set_pipeline(&kit.temporal_pipeline);
            pass.set_bind_group(0, &temporal_group, &[]);
            pass.dispatch_workgroups(gx, gy, 1);
        }

        let filter1_group = self.groups.get(
            &self.device,
            &wgpu::BindGroupDescriptor {
                label: Some("sun sigma filter 1"),
                layout: &kit.filter1_layout,
                entries: &[
                    wgpu::BindGroupEntry {
                        binding: 0,
                        resource: sigma.frame.value.as_entire_binding(),
                    },
                    wgpu::BindGroupEntry {
                        binding: 1,
                        resource: wgpu::BindingResource::TextureView(&fresh.world.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 2,
                        resource: wgpu::BindingResource::TextureView(&fresh.normal.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 11,
                        resource: wgpu::BindingResource::TextureView(&sigma.ping.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 12,
                        resource: wgpu::BindingResource::TextureView(&sigma.pong.view),
                    },
                ],
            },
        );
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("sun sigma filter 1"),
                timestamp_writes: None,
            });
            pass.set_pipeline(&kit.filter1_pipeline);
            pass.set_bind_group(0, &filter1_group, &[]);
            pass.dispatch_workgroups(gx, gy, 1);
        }

        let filter2_group = self.groups.get(
            &self.device,
            &wgpu::BindGroupDescriptor {
                label: Some("sun sigma filter 2"),
                layout: &kit.filter2_layout,
                entries: &[
                    wgpu::BindGroupEntry {
                        binding: 0,
                        resource: sigma.frame.value.as_entire_binding(),
                    },
                    wgpu::BindGroupEntry {
                        binding: 1,
                        resource: wgpu::BindingResource::TextureView(&fresh.world.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 2,
                        resource: wgpu::BindingResource::TextureView(&fresh.normal.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 11,
                        resource: wgpu::BindingResource::TextureView(&sigma.pong.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 13,
                        resource: wgpu::BindingResource::TextureView(&fresh.visibility.view),
                    },
                ],
            },
        );
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("sun sigma filter 2"),
                timestamp_writes: end_timestamp,
            });
            pass.set_pipeline(&kit.filter2_pipeline);
            pass.set_bind_group(0, &filter2_group, &[]);
            pass.dispatch_workgroups(gx, gy, 1);
        }
        true
    }

    /// Encodes the RT 1-SPP SIGMA ray pass + 3-pass shared SIGMA denoiser.
    pub(super) fn encode_sun_sigma_rt(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        timestamp_writes: Option<wgpu::ComputePassTimestampWrites<'_>>,
    ) -> bool {
        let Some(state) = self.view.primary.as_ref() else {
            return false;
        };
        let (Some(kit), Some(t), Some(fresh), Some(hw)) = (
            state.sun_sigma.as_ref(),
            state.targets.as_ref(),
            self.view.fresh.as_ref().and_then(|f| f.targets.as_ref()),
            self.hardware_shadows.as_ref(),
        ) else {
            return false;
        };
        let (Some(rt_layout), Some(rt_pipeline), Some(sigma)) = (
            kit.rt_layout.as_ref(),
            kit.rt_pipeline.as_ref(),
            t.sun_sigma.as_ref(),
        ) else {
            return false;
        };
        let [w, h] = sigma.size;
        let gx = w.div_ceil(8);
        let gy = h.div_ceil(4);

        let rt_group = self.groups.get(
            &self.device,
            &wgpu::BindGroupDescriptor {
                label: Some("sun sigma RT sample"),
                layout: rt_layout,
                entries: &[
                    wgpu::BindGroupEntry {
                        binding: 0,
                        resource: sigma.frame.value.as_entire_binding(),
                    },
                    wgpu::BindGroupEntry {
                        binding: 1,
                        resource: hw.scene().as_binding(),
                    },
                    wgpu::BindGroupEntry {
                        binding: 2,
                        resource: wgpu::BindingResource::TextureView(&fresh.world.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 3,
                        resource: wgpu::BindingResource::TextureView(&fresh.normal.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 4,
                        resource: wgpu::BindingResource::TextureView(&t.hit.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 5,
                        resource: wgpu::BindingResource::TextureView(&t.tiles.view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 6,
                        resource: wgpu::BindingResource::TextureView(&fresh.visibility.view),
                    },
                ],
            },
        );
        let start_ts = timestamp_writes
            .as_ref()
            .and_then(|t| {
                t.beginning_of_pass_write_index
                    .map(|idx| wgpu::ComputePassTimestampWrites {
                        query_set: t.query_set,
                        beginning_of_pass_write_index: Some(idx),
                        end_of_pass_write_index: None,
                    })
            });
        let end_ts = timestamp_writes.and_then(|t| {
            t.end_of_pass_write_index
                .map(|idx| wgpu::ComputePassTimestampWrites {
                    query_set: t.query_set,
                    beginning_of_pass_write_index: None,
                    end_of_pass_write_index: Some(idx),
                })
        });
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("sun sigma RT sample"),
                timestamp_writes: start_ts,
            });
            pass.set_pipeline(rt_pipeline);
            pass.set_bind_group(0, &rt_group, &[]);
            pass.dispatch_workgroups(gx, gy, 1);
        }
        self.encode_sun_sigma_denoise(encoder, end_ts)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn validate_wgsl(source: &str) {
        let module = naga::front::wgsl::parse_str(source).unwrap();
        naga::valid::Validator::new(
            naga::valid::ValidationFlags::all(),
            naga::valid::Capabilities::all(),
        )
        .validate(&module)
        .unwrap();
    }

    #[test]
    fn sun_sigma_shaders_validate() {
        validate_wgsl(include_str!("../shaders/sun_sigma.wgsl"));
        validate_wgsl(&sigma_rt_source());
    }
}
