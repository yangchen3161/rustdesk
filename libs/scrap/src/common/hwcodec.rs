use crate::{
    codec::{base_bitrate, codec_thread_num, enable_hwcodec_option, EncoderApi, EncoderCfg},
    convert::*,
    CodecFormat, EncodeInput, ImageFormat, ImageRgb, Pixfmt, HW_STRIDE_ALIGN,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{
    anyhow::{anyhow, bail, Context},
    bytes::Bytes,
    log,
    serde_derive::{Deserialize, Serialize},
    serde_json, ResultType,
};
use hwcodec::{
    common::{
        DataFormat, HwcodecErrno,
        Quality::{self, *},
        RateControl::{self, *},
    },
    ffmpeg::AVPixelFormat,
    ffmpeg_ram::{
        decode::{DecodeContext, DecodeFrame, Decoder},
        encode::{EncodeContext, EncodeFrame, Encoder},
        ffmpeg_linesize_offset_length, CodecInfo,
    },
};
#[cfg(target_os = "macos")]
use std::{
    sync::{
        atomic::{AtomicU8, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

#[cfg(all(test, windows, feature = "vram"))]
mod tests;

const DEFAULT_PIXFMT: AVPixelFormat = AVPixelFormat::AV_PIX_FMT_NV12;
pub const DEFAULT_FPS: i32 = 30;
const DEFAULT_GOP: i32 = i32::MAX;
const DEFAULT_HW_QUALITY: Quality = Quality_Default;
const VIDEOTOOLBOX_WARMUP_MAX_RETRIES: usize = 6;
pub const ERR_HEVC_POC: i32 = HwcodecErrno::HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC as i32;

crate::generate_call_macro!(call_yuv, false);

#[cfg(not(target_os = "android"))]
lazy_static::lazy_static! {
    static ref CONFIG: std::sync::Arc<std::sync::Mutex<Option<HwCodecConfig>>> = Default::default();
    static ref CONFIG_SET_BY_IPC: std::sync::Arc<std::sync::Mutex<bool>> = Default::default();
}

#[derive(Debug, Clone)]
pub struct HwRamEncoderConfig {
    pub name: String,
    pub mc_name: Option<String>,
    pub width: usize,
    pub height: usize,
    pub quality: f32,
    pub keyframe_interval: Option<usize>,
}

pub struct HwRamEncoder {
    encoder: Encoder,
    pub format: DataFormat,
    pub pixfmt: AVPixelFormat,
    bitrate: u32, //kbs
    config: HwRamEncoderConfig,
    is_videotoolbox: bool,
    warmed_up: bool,
    last_pts: Option<i64>,
}

fn next_frame_pts(ms: i64, last_pts: Option<i64>) -> i64 {
    last_pts.map_or(ms, |p| ms.max(p.saturating_add(1)))
}

fn retry_warmup(is_videotoolbox: bool, warmed_up: bool, code: i32, retries: usize) -> bool {
    is_videotoolbox && !warmed_up && code == -1 && retries < VIDEOTOOLBOX_WARMUP_MAX_RETRIES
}

impl EncoderApi for HwRamEncoder {
    fn new(cfg: EncoderCfg, _i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        match cfg {
            EncoderCfg::HWRAM(config) => {
                let rc = Self::rate_control(&config);
                let mut bitrate =
                    Self::bitrate(&config.name, config.width, config.height, config.quality);
                bitrate = Self::check_bitrate_range(&config, bitrate);
                let gop = config.keyframe_interval.unwrap_or(DEFAULT_GOP as _) as i32;
                let ctx = EncodeContext {
                    name: config.name.clone(),
                    mc_name: config.mc_name.clone(),
                    width: config.width as _,
                    height: config.height as _,
                    pixfmt: DEFAULT_PIXFMT,
                    align: HW_STRIDE_ALIGN as _,
                    kbs: bitrate as i32,
                    fps: DEFAULT_FPS,
                    gop,
                    quality: DEFAULT_HW_QUALITY,
                    rc,
                    q: -1,
                    thread_count: codec_thread_num(16) as _, // ffmpeg's thread_count is used for cpu
                };
                let format = match Encoder::format_from_name(config.name.clone()) {
                    Ok(format) => format,
                    Err(_) => {
                        return Err(anyhow!(format!(
                            "failed to get format from name:{}",
                            config.name
                        )))
                    }
                };
                match Encoder::new(ctx.clone()) {
                    Ok(encoder) => Ok(HwRamEncoder {
                        encoder,
                        format,
                        pixfmt: ctx.pixfmt,
                        bitrate,
                        is_videotoolbox: config.name.ends_with("_videotoolbox"),
                        warmed_up: false,
                        last_pts: None,
                        config,
                    }),
                    Err(_) => Err(anyhow!(format!("Failed to create encoder"))),
                }
            }
            _ => Err(anyhow!("encoder type mismatch")),
        }
    }

    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        for frame in self
            .encode(input.yuv()?, ms)
            .with_context(|| "Failed to encode")?
        {
            frames.push(EncodedVideoFrame {
                data: Bytes::from(frame.data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }
        if frames.len() > 0 {
            let frames = EncodedVideoFrames {
                frames: frames.into(),
                ..Default::default()
            };
            match self.format {
                DataFormat::H264 => vf.set_h264s(frames),
                DataFormat::H265 => vf.set_h265s(frames),
                _ => bail!("unsupported format: {:?}", self.format),
            }
            Ok(vf)
        } else {
            Err(anyhow!("no valid frame"))
        }
    }

    fn request_keyframe(&mut self) -> ResultType<()> {
        let mut ctx = self.encoder.ctx.clone();
        ctx.kbs = self.bitrate as i32;
        self.encoder = Encoder::new(ctx).map_err(|_| anyhow!("failed to restart RAM encoder"))?;
        self.warmed_up = false;
        Ok(())
    }

    fn yuvfmt(&self) -> crate::EncodeYuvFormat {
        let pixfmt = if self.pixfmt == AVPixelFormat::AV_PIX_FMT_NV12 {
            Pixfmt::NV12
        } else {
            Pixfmt::I420
        };
        let stride = self
            .encoder
            .linesize
            .clone()
            .drain(..)
            .map(|i| i as usize)
            .collect();
        crate::EncodeYuvFormat {
            pixfmt,
            w: self.encoder.ctx.width as _,
            h: self.encoder.ctx.height as _,
            stride,
            u: self.encoder.offset[0] as _,
            v: if pixfmt == Pixfmt::NV12 {
                0
            } else {
                self.encoder.offset[1] as _
            },
        }
    }

    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        false
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let mut bitrate = Self::bitrate(
            &self.config.name,
            self.config.width,
            self.config.height,
            ratio,
        );
        if bitrate > 0 {
            bitrate = Self::check_bitrate_range(&self.config, bitrate);
            self.encoder.set_bitrate(bitrate as _).ok();
            self.bitrate = bitrate;
        }
        self.config.quality = ratio;
        Ok(())
    }

    fn bitrate(&self) -> u32 {
        self.bitrate
    }

    fn support_changing_quality(&self) -> bool {
        ["vaapi"].iter().all(|&x| !self.config.name.contains(x))
    }

    fn latency_free(&self) -> bool {
        ["mediacodec", "videotoolbox"]
            .iter()
            .all(|&x| !self.config.name.contains(x))
    }

    fn is_hardware(&self) -> bool {
        true
    }

    fn disable(&self) {
        HwCodecConfig::clear(false, true);
    }
}

impl HwRamEncoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let best = CodecInfo::prioritized(HwCodecConfig::get().ram_encode);
        match format {
            CodecFormat::H264 => {
                if let Some(v) = best.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = best.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        info
    }

    pub fn encode(&mut self, yuv: &[u8], ms: i64) -> ResultType<Vec<EncodeFrame>> {
        let mut retries = 0;
        loop {
            let effective_ms = next_frame_pts(ms, self.last_pts);
            let result = self.encoder.encode(yuv, effective_ms);
            self.last_pts = Some(effective_ms);
            match result {
                Ok(frames) => {
                    self.warmed_up |= !frames.is_empty();
                    return Ok(std::mem::take(frames));
                }
                // VideoToolbox can accept the input but have no packet ready yet. Feed the
                // actual first desktop again, including when the desktop is completely idle.
                Err(code) if retry_warmup(self.is_videotoolbox, self.warmed_up, code, retries) => {
                    retries += 1;
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                Err(code) => bail!("RAM encode failed: {}", code),
            }
        }
    }

    fn rate_control(_config: &HwRamEncoderConfig) -> RateControl {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            return RC_VBR;
        }
        RC_CBR
    }

    pub fn bitrate(name: &str, width: usize, height: usize, ratio: f32) -> u32 {
        Self::calc_bitrate(width, height, ratio, name.contains("h264"))
    }

    pub fn calc_bitrate(width: usize, height: usize, ratio: f32, h264: bool) -> u32 {
        let base = base_bitrate(width as _, height as _) as f32 * ratio;
        let threshold = 2000.0;
        let decay_rate = 0.001; // 1000 * 0.001 = 1
        let factor: f32 = if cfg!(target_os = "android") {
            // https://stackoverflow.com/questions/26110337/what-are-valid-bit-rates-to-set-for-mediacodec?rq=3
            if base > threshold {
                1.0 + 4.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                5.0
            }
        } else if h264 {
            if base > threshold {
                1.0 + 1.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                2.0
            }
        } else {
            if base > threshold {
                1.0 + 0.5 / (1.0 + (base - threshold) * decay_rate)
            } else {
                1.5
            }
        };
        (base * factor) as u32
    }

    pub fn check_bitrate_range(_config: &HwRamEncoderConfig, bitrate: u32) -> u32 {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            let info = crate::android::ffi::get_codec_info();
            if let Some(info) = info {
                if let Some(codec) = info
                    .codecs
                    .iter()
                    .find(|c| Some(c.name.clone()) == _config.mc_name && c.is_encoder)
                {
                    if codec.max_bitrate > codec.min_bitrate {
                        if bitrate > codec.max_bitrate {
                            return codec.max_bitrate;
                        }
                        if bitrate < codec.min_bitrate {
                            return codec.min_bitrate;
                        }
                    }
                }
            }
        }
        bitrate
    }
}

pub struct HwRamDecoder {
    decoder: Decoder,
    pub info: CodecInfo,
}

impl HwRamDecoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let soft = CodecInfo::soft();
        match format {
            CodecFormat::H264 => {
                if let Some(v) = soft.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = soft.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        if enable_hwcodec_option() {
            let best = CodecInfo::prioritized(HwCodecConfig::get().ram_decode);
            match format {
                CodecFormat::H264 => {
                    if let Some(v) = best.h264 {
                        info = Some(v);
                    }
                }
                CodecFormat::H265 => {
                    if let Some(v) = best.h265 {
                        info = Some(v);
                    }
                }
                _ => {}
            }
        }
        info
    }

    pub fn new(format: CodecFormat) -> ResultType<Self> {
        let info = HwRamDecoder::try_get(format);
        log::info!("try create {info:?} ram decoder");
        let Some(info) = info else {
            bail!("unsupported format: {:?}", format);
        };
        let ctx = DecodeContext {
            name: info.name.clone(),
            device_type: info.hwdevice.clone(),
            thread_count: codec_thread_num(16) as _,
        };
        match Decoder::new(ctx) {
            Ok(decoder) => Ok(HwRamDecoder { decoder, info }),
            Err(_) => {
                HwCodecConfig::clear(false, false);
                Err(anyhow!(format!("Failed to create decoder")))
            }
        }
    }
    pub fn decode<'a>(&'a mut self, data: &[u8]) -> ResultType<Vec<HwRamDecoderImage<'a>>> {
        match self.decoder.decode(data) {
            Ok(v) => Ok(v.iter().map(|f| HwRamDecoderImage { frame: f }).collect()),
            Err(e) => Err(anyhow!(e)),
        }
    }
}

pub struct HwRamDecoderImage<'a> {
    frame: &'a DecodeFrame,
}

impl HwRamDecoderImage<'_> {
    // rgb [in/out] fmt and stride must be set in ImageRgb
    pub fn to_fmt(&self, rgb: &mut ImageRgb, i420: &mut Vec<u8>) -> ResultType<()> {
        let frame = self.frame;
        let width = frame.width;
        let height = frame.height;
        rgb.w = width as _;
        rgb.h = height as _;
        let dst_align = rgb.align();
        let bytes_per_row = (rgb.w * 4 + dst_align - 1) & !(dst_align - 1);
        rgb.raw.resize(rgb.h * bytes_per_row, 0);
        match frame.pixfmt {
            AVPixelFormat::AV_PIX_FMT_NV12 => {
                // I420ToARGB is much faster than NV12ToARGB in tests on Windows
                if cfg!(windows) {
                    let Ok((linesize_i420, offset_i420, len_i420)) = ffmpeg_linesize_offset_length(
                        AVPixelFormat::AV_PIX_FMT_YUV420P,
                        width as _,
                        height as _,
                        HW_STRIDE_ALIGN,
                    ) else {
                        bail!("failed to get i420 linesize, offset, length");
                    };
                    i420.resize(len_i420 as _, 0);
                    let i420_offset_y = unsafe { i420.as_ptr().add(0) as _ };
                    let i420_offset_u = unsafe { i420.as_ptr().add(offset_i420[0] as _) as _ };
                    let i420_offset_v = unsafe { i420.as_ptr().add(offset_i420[1] as _) as _ };
                    call_yuv!(NV12ToI420(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        width,
                        height,
                    ));
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => I420ToARGB,
                        ImageFormat::ABGR => I420ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                } else {
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => NV12ToARGB,
                        ImageFormat::ABGR => NV12ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                }
            }
            AVPixelFormat::AV_PIX_FMT_YUV420P => {
                let f = match rgb.fmt() {
                    ImageFormat::ARGB => I420ToARGB,
                    ImageFormat::ABGR => I420ToABGR,
                    _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                };
                call_yuv!(f(
                    frame.data[0].as_ptr(),
                    frame.linesize[0],
                    frame.data[1].as_ptr(),
                    frame.linesize[1],
                    frame.data[2].as_ptr(),
                    frame.linesize[2],
                    rgb.raw.as_mut_ptr(),
                    bytes_per_row as _,
                    width,
                    height,
                ));
            }
        }
        Ok(())
    }
}

#[cfg(target_os = "android")]
fn get_mime_type(codec: DataFormat) -> &'static str {
    match codec {
        DataFormat::VP8 => "video/x-vnd.on2.vp8",
        DataFormat::VP9 => "video/x-vnd.on2.vp9",
        DataFormat::AV1 => "video/av01",
        DataFormat::H264 => "video/avc",
        DataFormat::H265 => "video/hevc",
    }
}

#[derive(Debug, Default, Serialize, Deserialize, Clone)]
pub struct HwCodecConfig {
    #[serde(default)]
    pub signature: u64,
    #[serde(default)]
    pub ram_encode: Vec<CodecInfo>,
    #[serde(default)]
    pub ram_decode: Vec<CodecInfo>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_encode: Vec<hwcodec::vram::FeatureContext>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_decode: Vec<hwcodec::vram::DecodeContext>,
}

// HwCodecConfig2 is used to store the config in json format,
// confy can't serde HwCodecConfig successfully if the non-first struct Vec is empty due to old toml version.
// struct T { a: Vec<A>, b: Vec<String>} will fail if b is empty, but struct T { a: Vec<String>, b: Vec<String>} is ok.
#[derive(Debug, Default, Serialize, Deserialize, Clone)]
struct HwCodecConfig2 {
    #[serde(default)]
    pub config: String,
}

// ipc server process start check process once, other process get from ipc server once
// install: --server start check process, check process send to --server,  ui get from --server
// portable: ui start check process, check process send to ui
// sciter and unilink: get from ipc server
impl HwCodecConfig {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn set(config: String) {
        let config = serde_json::from_str(&config).unwrap_or_default();
        log::info!("set hwcodec config");
        log::debug!("{config:?}");
        #[cfg(any(windows, target_os = "macos"))]
        hbb_common::config::common_store(
            &HwCodecConfig2 {
                config: serde_json::to_string_pretty(&config).unwrap_or_default(),
            },
            "_hwcodec",
        );
        *CONFIG.lock().unwrap() = Some(config);
        *CONFIG_SET_BY_IPC.lock().unwrap() = true;
    }

    pub fn get() -> HwCodecConfig {
        #[cfg(target_os = "android")]
        {
            let info = crate::android::ffi::get_codec_info();
            log::info!("all codec info: {info:?}");
            struct T {
                name_prefix: &'static str,
                data_format: DataFormat,
            }
            let ts = vec![
                T {
                    name_prefix: "h264",
                    data_format: DataFormat::H264,
                },
                T {
                    name_prefix: "hevc",
                    data_format: DataFormat::H265,
                },
            ];
            let mut e = vec![];
            if let Some(info) = info {
                ts.iter().for_each(|t| {
                    let codecs: Vec<_> = info
                        .codecs
                        .iter()
                        .filter(|c| {
                            c.is_encoder
                                && c.mime_type.as_str() == get_mime_type(t.data_format)
                                && c.nv12
                                && c.hw == Some(true) //only use hardware codec
                        })
                        .collect();
                    let screen_wh = std::cmp::max(info.w, info.h);
                    let mut best = None;
                    if let Some(codec) = codecs
                        .iter()
                        .find(|c| c.max_width >= screen_wh && c.max_height >= screen_wh)
                    {
                        best = Some(codec.name.clone());
                    } else {
                        // find the max resolution
                        let mut max_area = 0;
                        for codec in codecs.iter() {
                            if codec.max_width * codec.max_height > max_area {
                                best = Some(codec.name.clone());
                                max_area = codec.max_width * codec.max_height;
                            }
                        }
                    }
                    if let Some(best) = best {
                        e.push(CodecInfo {
                            name: format!("{}_mediacodec", t.name_prefix),
                            mc_name: Some(best),
                            format: t.data_format,
                            hwdevice: hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE,
                            priority: 0,
                        });
                    }
                });
            }
            log::debug!("e: {e:?}");
            HwCodecConfig {
                ram_encode: e,
                ..Default::default()
            }
        }
        #[cfg(target_os = "macos")]
        {
            let config = CONFIG.lock().unwrap().clone().unwrap_or_default();
            if config.ram_encode.is_empty() {
                start_check_process();
            }
            config
        }
        #[cfg(windows)]
        {
            let config = CONFIG.lock().unwrap().clone();
            match config {
                Some(c) => c,
                None => {
                    log::info!("try load cached hwcodec config");
                    let c = hbb_common::config::common_load::<HwCodecConfig2>("_hwcodec");
                    let c: HwCodecConfig = serde_json::from_str(&c.config).unwrap_or_default();
                    let new_signature = hwcodec::common::get_gpu_signature();
                    if c.signature == new_signature {
                        log::debug!("load cached hwcodec config: {c:?}");
                        *CONFIG.lock().unwrap() = Some(c.clone());
                        c
                    } else {
                        log::info!(
                            "gpu signature changed, {} -> {}",
                            c.signature,
                            new_signature
                        );
                        HwCodecConfig::default()
                    }
                }
            }
        }
        #[cfg(target_os = "linux")]
        {
            CONFIG.lock().unwrap().clone().unwrap_or_default()
        }
        #[cfg(target_os = "ios")]
        {
            HwCodecConfig::default()
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn get_set_value() -> Option<HwCodecConfig> {
        let set = CONFIG_SET_BY_IPC.lock().unwrap().clone();
        if set {
            CONFIG.lock().unwrap().clone()
        } else {
            None
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn already_set() -> bool {
        CONFIG_SET_BY_IPC.lock().unwrap().clone()
    }

    pub fn clear(vram: bool, encode: bool) {
        log::info!("clear hwcodec config, vram: {vram}, encode: {encode}");
        #[cfg(target_os = "android")]
        crate::android::ffi::clear_codec_info();
        #[cfg(not(target_os = "android"))]
        {
            let mut c = CONFIG.lock().unwrap();
            if let Some(c) = c.as_mut() {
                if vram {
                    #[cfg(feature = "vram")]
                    if encode {
                        c.vram_encode = vec![];
                    } else {
                        c.vram_decode = vec![];
                    }
                } else {
                    if encode {
                        c.ram_encode = vec![];
                    } else {
                        c.ram_decode = vec![];
                    }
                }
            }
        }
        crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    }
}

pub fn check_available_hwcodec() -> String {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    hwcodec::common::setup_parent_death_signal();
    serde_json::to_string(&probe_hwcodec_config_in_process()).unwrap_or_default()
}

#[cfg(target_os = "macos")]
fn probe_macos_videotoolbox_encoders(ctx: EncodeContext) -> Vec<CodecInfo> {
    let candidate = CodecInfo {
        name: "hevc_videotoolbox".to_owned(),
        mc_name: None,
        format: DataFormat::H265,
        priority: 0,
        hwdevice: hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE,
    };
    let (width, height) = (ctx.width as usize, ctx.height as usize);
    let Ok((_, _, len)) = ffmpeg_linesize_offset_length(ctx.pixfmt, width, height, ctx.align as _)
    else {
        return Vec::new();
    };
    if len <= 0 {
        return Vec::new();
    }
    let config = HwRamEncoderConfig {
        name: candidate.name.clone(),
        mc_name: None,
        width,
        height,
        quality: crate::codec::BR_BALANCED,
        keyframe_interval: None,
    };
    // The dependency's ARM64 probe submits only once. Use the same bounded
    // VideoToolbox warm-up as a live encoder, with a probe-only NV12 buffer.
    let yuv = vec![128; len as usize];
    match HwRamEncoder::new(EncoderCfg::HWRAM(config), false)
        .and_then(|mut encoder| encoder.encode(&yuv, 0))
    {
        Ok(frames) if frames.iter().any(|f| f.key == 1) => vec![candidate],
        Ok(_) => Vec::new(),
        Err(err) => {
            log::trace!("VideoToolbox capability probe failed: {err}");
            Vec::new()
        }
    }
}

fn probe_hwcodec_config_in_process() -> HwCodecConfig {
    probe_hwcodec_for_signature(hwcodec::common::get_gpu_signature())
}

fn probe_hwcodec_for_signature(signature: u64) -> HwCodecConfig {
    let ctx = EncodeContext {
        name: String::from(""),
        mc_name: None,
        width: 1280,
        height: 720,
        pixfmt: DEFAULT_PIXFMT,
        align: HW_STRIDE_ALIGN as _,
        kbs: 1000,
        fps: DEFAULT_FPS,
        gop: DEFAULT_GOP,
        quality: DEFAULT_HW_QUALITY,
        rc: RC_CBR,
        q: -1,
        thread_count: 4,
    };
    #[cfg(feature = "vram")]
    let vram = crate::vram::check_available_vram();
    #[cfg(all(feature = "vram", not(target_os = "macos")))]
    let vram_string = vram.2;
    #[cfg(not(any(feature = "vram", target_os = "macos")))]
    let vram_string = "".to_owned();
    let c = HwCodecConfig {
        #[cfg(target_os = "macos")]
        ram_encode: probe_macos_videotoolbox_encoders(ctx),
        #[cfg(not(target_os = "macos"))]
        ram_encode: Encoder::available_encoders(ctx, Some(vram_string)),
        ram_decode: Decoder::available_decoders(),
        #[cfg(feature = "vram")]
        vram_encode: vram.0,
        #[cfg(feature = "vram")]
        vram_decode: vram.1,
        signature,
    };
    log::debug!("{c:?}");
    c
}

#[cfg(target_os = "macos")]
struct MacProbeState {
    state: AtomicU8,
    last_fail_at: Mutex<Option<Instant>>,
}

#[cfg(target_os = "macos")]
impl MacProbeState {
    const IDLE: u8 = 0;
    const PROBING: u8 = 1;
    const READY: u8 = 2;
    const RETRY_DELAY: Duration = Duration::from_secs(10);

    const fn new() -> Self {
        Self {
            state: AtomicU8::new(Self::IDLE),
            last_fail_at: Mutex::new(None),
        }
    }

    fn try_begin(&self, now: Instant) -> bool {
        if self
            .state
            .compare_exchange(
                Self::IDLE,
                Self::PROBING,
                Ordering::AcqRel,
                Ordering::Acquire,
            )
            .is_err()
        {
            return false;
        }
        if self
            .last_fail_at
            .lock()
            .unwrap()
            .is_some_and(|at| now.saturating_duration_since(at) < Self::RETRY_DELAY)
        {
            self.state.store(Self::IDLE, Ordering::Release);
            return false;
        }
        true
    }

    fn finish(&self, success: bool, now: Instant) {
        if success {
            self.state.store(Self::READY, Ordering::Release);
        } else {
            *self.last_fail_at.lock().unwrap() = Some(now);
            self.state.store(Self::IDLE, Ordering::Release);
        }
    }
}

#[cfg(target_os = "macos")]
static MACOS_PROBE: MacProbeState = MacProbeState::new();

#[cfg(target_os = "macos")]
fn load_or_probe_macos_hwcodec() -> bool {
    let signature = hwcodec::common::get_gpu_signature();
    let usable = |c: &HwCodecConfig| {
        c.signature == signature && !c.ram_encode.is_empty() && !c.ram_decode.is_empty()
    };
    let cached = CONFIG.lock().unwrap().clone().filter(usable);
    let cached = cached.or_else(|| {
        let disk = hbb_common::config::common_load::<HwCodecConfig2>("_hwcodec");
        serde_json::from_str(&disk.config).ok().filter(usable)
    });
    let encoder_ready = if let Some(config) = cached {
        *CONFIG.lock().unwrap() = Some(config);
        *CONFIG_SET_BY_IPC.lock().unwrap() = true;
        true
    } else {
        publish_macos_probe(probe_hwcodec_for_signature(signature))
    };
    crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    encoder_ready
}

#[cfg(target_os = "macos")]
fn publish_macos_probe(mut config: HwCodecConfig) -> bool {
    if config.ram_decode.is_empty() {
        if let Some(previous) = CONFIG
            .lock()
            .unwrap()
            .as_ref()
            .filter(|c| c.signature == config.signature)
        {
            config.ram_decode.clone_from(&previous.ram_decode);
        }
    }
    if config.ram_encode.is_empty() {
        // Keep usable decoders live during encoder retry, without caching a failed probe on disk.
        if !config.ram_decode.is_empty() {
            *CONFIG.lock().unwrap() = Some(config);
            *CONFIG_SET_BY_IPC.lock().unwrap() = true;
        }
        return false;
    }
    match serde_json::to_string(&config) {
        Ok(config) => {
            HwCodecConfig::set(config);
            true
        }
        Err(err) => {
            log::error!("Failed to serialize hwcodec config: {err}");
            false
        }
    }
}

#[cfg(target_os = "macos")]
pub fn start_check_process() {
    if !enable_hwcodec_option() || !MACOS_PROBE.try_begin(Instant::now()) {
        return;
    }
    if let Err(err) = std::thread::Builder::new()
        .name("hwcodec-probe".into())
        .spawn(|| {
            let success = std::panic::catch_unwind(load_or_probe_macos_hwcodec).unwrap_or(false);
            MACOS_PROBE.finish(success, Instant::now());
        })
    {
        MACOS_PROBE.finish(false, Instant::now());
        log::warn!("Unable to start hardware codec probe: {err}");
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios", target_os = "macos")))]
pub fn start_check_process() {
    if !enable_hwcodec_option() || HwCodecConfig::already_set() {
        return;
    }
    use std::sync::Once;
    let f = || {
        use hbb_common::allow_err;
        if let Ok(exe) = std::env::current_exe() {
            if let Some(_) = exe.file_name().to_owned() {
                let arg = "--check-hwcodec-config";
                if let Ok(mut child) = std::process::Command::new(exe).arg(arg).spawn() {
                    #[cfg(windows)]
                    hwcodec::common::child_exit_when_parent_exit(child.id());
                    // wait up to 30 seconds, it maybe slow on windows startup for poorly performing machines
                    for _ in 0..30 {
                        std::thread::sleep(std::time::Duration::from_secs(1));
                        if let Ok(Some(_)) = child.try_wait() {
                            break;
                        }
                    }
                    allow_err!(child.kill());
                    std::thread::sleep(std::time::Duration::from_millis(30));
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            log::info!("Check hwcodec config, exit with: {status}")
                        }
                        Ok(None) => {
                            log::info!(
                                "Check hwcodec config, status not ready yet, let's really wait"
                            );
                            let res = child.wait();
                            log::info!("Check hwcodec config, wait result: {res:?}");
                        }
                        Err(e) => {
                            log::error!("Check hwcodec config, error attempting to wait: {e}")
                        }
                    }
                }
            }
        };
    };
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        std::thread::spawn(f);
    });
}

#[cfg(test)]
mod warmup_tests {
    use super::{next_frame_pts, retry_warmup, VIDEOTOOLBOX_WARMUP_MAX_RETRIES};

    #[test]
    fn pts_advances_across_retries_and_backward_timestamps() {
        let mut last = None;
        for (ms, expected) in [(0, 0), (0, 1), (0, 2), (1, 3), (22, 22), (5, 23)] {
            last = Some(next_frame_pts(ms, last));
            assert_eq!(last, Some(expected));
        }
        assert_eq!(next_frame_pts(0, Some(i64::MAX)), i64::MAX);
    }

    #[test]
    fn only_retry_bounded_videotoolbox_startup_delay() {
        for attempt in 0..VIDEOTOOLBOX_WARMUP_MAX_RETRIES {
            assert!(retry_warmup(true, false, -1, attempt));
        }
        assert!(!retry_warmup(
            true,
            false,
            -1,
            VIDEOTOOLBOX_WARMUP_MAX_RETRIES
        ));
        assert!(!retry_warmup(true, true, -1, 0));
        assert!(!retry_warmup(false, false, -1, 0));
        assert!(!retry_warmup(true, false, -2, 0));
    }
}

#[cfg(all(test, target_os = "macos"))]
mod macos_probe_tests {
    use super::*;

    static CONFIG_TEST: Mutex<()> = Mutex::new(());

    #[test]
    fn decoder_only_probe_publishes_immediately_and_keeps_encoder_retryable() {
        let _guard = CONFIG_TEST.lock().unwrap();
        let saved = CONFIG.lock().unwrap().take();
        let saved_set = HwCodecConfig::already_set();
        let start = Instant::now();
        let state = MacProbeState::new();
        assert!(state.try_begin(start));
        state.finish(
            publish_macos_probe(HwCodecConfig {
                signature: 67,
                ram_decode: vec![CodecInfo::default()],
                ..Default::default()
            }),
            start,
        );
        assert_eq!(HwCodecConfig::get_set_value().unwrap().ram_decode.len(), 1);
        assert!(!state.try_begin(start + Duration::from_secs(9)));
        assert!(state.try_begin(start + Duration::from_secs(10)));
        assert!(!publish_macos_probe(HwCodecConfig {
            signature: 67,
            ..Default::default()
        }));
        assert_eq!(HwCodecConfig::get_set_value().unwrap().ram_decode.len(), 1);
        *CONFIG.lock().unwrap() = saved;
        *CONFIG_SET_BY_IPC.lock().unwrap() = saved_set;
    }

    #[test]
    fn transient_failure_retries_after_cooldown_and_success_stays_ready() {
        let state = MacProbeState::new();
        let start = Instant::now();
        assert!(state.try_begin(start));
        assert!(!state.try_begin(start));
        state.finish(false, start);
        assert!(!state.try_begin(start + Duration::from_millis(9999)));
        assert!(state.try_begin(start + Duration::from_secs(10)));
        state.finish(true, start + Duration::from_secs(11));
        assert!(!state.try_begin(start + Duration::from_secs(3600)));
    }

    #[test]
    fn get_does_not_wait_for_a_pending_probe_and_sees_its_result() {
        let _guard = CONFIG_TEST.lock().unwrap();
        let saved = CONFIG.lock().unwrap().take();
        assert!(MACOS_PROBE.try_begin(Instant::now()));
        let (tx, rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || tx.send(HwCodecConfig::get()).unwrap());
        let cold = rx.recv_timeout(Duration::from_secs(1)).unwrap();
        worker.join().unwrap();
        assert!(cold.ram_encode.is_empty());
        assert_eq!(cold.signature, 0);
        *CONFIG.lock().unwrap() = Some(HwCodecConfig {
            signature: 919,
            ram_encode: vec![CodecInfo::default()],
            ..Default::default()
        });
        let cached = HwCodecConfig::get();
        *CONFIG.lock().unwrap() = saved;
        MACOS_PROBE
            .state
            .store(MacProbeState::IDLE, Ordering::Release);
        assert_eq!(cached.signature, 919);
        assert_eq!(cached.ram_encode.len(), 1);
    }
}
