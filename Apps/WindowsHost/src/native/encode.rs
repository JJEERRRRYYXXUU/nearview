//! Hardware-first Media Foundation encoder. Process events, configuration
//! and output on the capture worker. Never block input or QUIC on an MFT.
use crate::packets::{Format, Frame, Packetizer};
use nearview_core::{wire::MAX_UNIT, Error, Result};
use std::{
    mem::ManuallyDrop,
    ptr::null_mut,
    time::{Duration, Instant},
};
use windows::{
    core::{Interface, Result as WinResult, GUID},
    Win32::{
        Foundation::E_FAIL,
        Graphics::{
            Direct3D11::*,
            Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_SAMPLE_DESC},
        },
        Media::MediaFoundation::*,
        System::{Com::CoTaskMemFree, Variant::VARIANT},
    },
};

pub struct Media {
    fine_timer: bool,
}
impl Media {
    pub fn enter() -> Result<Self> {
        unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) }.map_err(|_| Error::Media)?;
        // Balance this request on every early exit. No idle process timer.
        let fine_timer = unsafe { windows::Win32::Media::timeBeginPeriod(1) } == 0;
        Ok(Self { fine_timer })
    }
}
impl Drop for Media {
    fn drop(&mut self) {
        unsafe {
            if self.fine_timer {
                windows::Win32::Media::timeEndPeriod(1);
            }
            let _ = MFShutdown();
        }
    }
}

fn codec(f: Format) -> GUID {
    if f.hevc {
        MFVideoFormat_HEVC
    } else {
        MFVideoFormat_H264
    }
}
fn enumerate(f: Format, hardware: bool) -> WinResult<Vec<IMFActivate>> {
    let filter = |guid| MFT_REGISTER_TYPE_INFO {
        guidMajorType: MFMediaType_Video,
        guidSubtype: guid,
    };
    let (input, output) = (filter(MFVideoFormat_NV12), filter(codec(f)));
    let flags = if hardware {
        MFT_ENUM_FLAG_HARDWARE
    } else {
        MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_ASYNCMFT
    };
    let (mut ptr, mut count) = (null_mut(), 0);
    unsafe {
        MFTEnumEx(
            MFT_CATEGORY_VIDEO_ENCODER,
            flags | MFT_ENUM_FLAG_SORTANDFILTER,
            Some(&input),
            Some(&output),
            &mut ptr,
            &mut count,
        )?;
        if ptr.is_null() {
            return Ok(vec![]);
        }
        let items = std::slice::from_raw_parts_mut(ptr, count as usize);
        let owned = items.iter_mut().filter_map(Option::take).collect();
        CoTaskMemFree(Some(ptr.cast()));
        Ok(owned)
    }
}

fn media_type(f: Format, output: bool, kbps: u32) -> WinResult<IMFMediaType> {
    let (w, h) = (u32::from(f.view.width), u32::from(f.view.height));
    let pair = |a: u32, b: u32| (u64::from(a) << 32) | u64::from(b);
    unsafe {
        let t = MFCreateMediaType()?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        t.SetGUID(
            &MF_MT_SUBTYPE,
            &if output { codec(f) } else { MFVideoFormat_NV12 },
        )?;
        t.SetUINT64(&MF_MT_FRAME_SIZE, pair(w, h))?;
        t.SetUINT64(&MF_MT_FRAME_RATE, pair(60, 1))?;
        t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pair(1, 1))?;
        t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        t.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
        t.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
        t.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
        t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
        if output {
            t.SetUINT32(&MF_MT_AVG_BITRATE, kbps * 1000)?;
            t.SetUINT32(&MF_MT_MPEG2_PROFILE, if f.hevc { 1 } else { 100 })?;
        } else {
            t.SetUINT32(&MF_MT_DEFAULT_STRIDE, w)?;
            t.SetUINT32(&MF_MT_ALL_SAMPLES_INDEPENDENT, 1)?;
            t.SetUINT32(&MF_MT_SAMPLE_SIZE, w * h * 3 / 2)?;
        }
        Ok(t)
    }
}
struct Active(IMFActivate);
impl Drop for Active {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.ShutdownObject();
        }
    }
}
struct Gpu {
    device: ID3D11Device,
    _manager: IMFDXGIDeviceManager,
}
impl Gpu {
    fn protect_context(device: &ID3D11Device) -> WinResult<()> {
        // Capture and the vendor transform share the same immediate context.
        unsafe {
            let lock: ID3D11Multithread = device.GetImmediateContext()?.cast()?;
            let _ = lock.SetMultithreadProtected(true);
            lock.GetMultithreadProtected().ok()
        }
    }
    fn attach(mft: &IMFTransform, device: &ID3D11Device) -> WinResult<Self> {
        Self::protect_context(device)?;
        unsafe {
            let (mut token, mut manager) = (0, None);
            MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
            let manager = manager.ok_or_else(|| windows::core::Error::from(E_FAIL))?;
            manager.ResetDevice(device, token)?;
            mft.ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, manager.as_raw() as usize)?;
            Ok(Self {
                device: device.clone(),
                _manager: manager,
            })
        }
    }
    fn buffer(&self, f: Format, data: &[u8]) -> WinResult<IMFMediaBuffer> {
        let (w, h) = (u32::from(f.view.width), u32::from(f.view.height));
        if data.len() != (w * h * 3 / 2) as usize {
            return Err(E_FAIL.into());
        }
        let desc = D3D11_TEXTURE2D_DESC {
            Width: w,
            Height: h,
            MipLevels: 1,
            ArraySize: 1,
            Format: DXGI_FORMAT_NV12,
            SampleDesc: DXGI_SAMPLE_DESC {
                Count: 1,
                Quality: 0,
            },
            Usage: D3D11_USAGE_DEFAULT,
            BindFlags: D3D11_BIND_VIDEO_ENCODER.0 as u32,
            ..Default::default()
        };
        let init = D3D11_SUBRESOURCE_DATA {
            pSysMem: data.as_ptr().cast(),
            SysMemPitch: w,
            SysMemSlicePitch: data.len() as u32,
        };
        let mut texture = None;
        unsafe {
            self.device
                .CreateTexture2D(&desc, Some(&init), Some(&mut texture))?;
            let tex = texture.ok_or_else(|| windows::core::Error::from(E_FAIL))?;
            let buf = MFCreateDXGISurfaceBuffer(&ID3D11Texture2D::IID, &tex, 0, false)?;
            buf.SetCurrentLength(data.len() as u32)?;
            Ok(buf)
        }
    }
}

fn memory(len: u32, alignment: u32) -> WinResult<IMFMediaBuffer> {
    if len == 0 || len > 64 * 1024 * 1024 {
        return Err(E_FAIL.into());
    }
    unsafe {
        if alignment > 1 {
            // MFT stream info gives bytes. MFCreateAlignedMemoryBuffer expects a mask.
            MFCreateAlignedMemoryBuffer(
                len,
                if alignment.is_power_of_two() {
                    alignment - 1
                } else {
                    alignment
                },
            )
        } else {
            MFCreateMemoryBuffer(len)
        }
    }
}
fn fill(bytes: &[u8], info: MFT_INPUT_STREAM_INFO) -> WinResult<IMFMediaBuffer> {
    let n = bytes.len() as u32;
    let buffer = memory(n.max(info.cbSize), info.cbAlignment)?;
    unsafe {
        let mut ptr = null_mut();
        buffer.Lock(&mut ptr, None, None)?;
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
        buffer.Unlock()?;
        buffer.SetCurrentLength(n)?;
    }
    Ok(buffer)
}

fn set(mft: &IMFTransform, field: &GUID, value: impl Into<VARIANT>) -> bool {
    unsafe {
        mft.cast::<ICodecAPI>()
            .is_ok_and(|api| api.SetValue(field, &value.into()).is_ok())
    }
}
struct Transform {
    mft: IMFTransform,
    _activation: Active,
    gpu: Option<Gpu>,
    events: Option<IMFMediaEventGenerator>,
    requests: u32,
    input: u32,
    output: u32,
    info: MFT_INPUT_STREAM_INFO,
    stamp: i64,
    bitrate: u32,
    mux: Packetizer,
    format: Format,
    hardware: bool,
}
impl Drop for Transform {
    fn drop(&mut self) {
        unsafe {
            let _ = self.mft.ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            let _ = self.mft.ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
            if self.gpu.is_some() {
                let _ = self.mft.ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, 0);
            }
        }
    }
}

impl Transform {
    fn open(
        a: IMFActivate,
        f: Format,
        hardware: bool,
        device: Option<&ID3D11Device>,
        kbps: u32,
    ) -> WinResult<Self> {
        let activation = Active(a);
        unsafe {
            let mft: IMFTransform = activation.0.ActivateObject()?;
            let attrs = mft.GetAttributes().ok();
            let flag = |key: &GUID| attrs.as_ref().and_then(|a| a.GetUINT32(key).ok()) == Some(1);
            let events = if flag(&MF_TRANSFORM_ASYNC) {
                mft.GetAttributes()?
                    .SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
                Some(mft.cast::<IMFMediaEventGenerator>()?)
            } else {
                None
            };
            if let Some(a) = &attrs {
                let _ = a.SetUINT32(&MF_LOW_LATENCY, 1);
            }
            let gpu = match device {
                Some(d) if flag(&MF_SA_D3D11_AWARE) => Some(Gpu::attach(&mft, d)?),
                Some(_) => return Err(E_FAIL.into()),
                None => None,
            };
            let (mut ins, mut outs) = ([0u32], [0u32]);
            let _ = mft.GetStreamIDs(&mut ins, &mut outs);
            let (input, output) = (ins[0], outs[0]);
            set(&mft, &CODECAPI_AVLowLatencyMode, true);
            set(&mft, &CODECAPI_AVEncMPVDefaultBPictureCount, 0u32);
            set(
                &mft,
                &CODECAPI_AVEncCommonRateControlMode,
                eAVEncCommonRateControlMode_CBR.0 as u32,
            );
            set(&mft, &CODECAPI_AVEncMPVGOPSize, 120u32);
            set(&mft, &CODECAPI_AVEncCommonQualityVsSpeed, 20u32);
            mft.SetOutputType(output, &media_type(f, true, kbps)?, 0)?;
            mft.SetInputType(input, &media_type(f, false, kbps)?, 0)?;
            set(&mft, &CODECAPI_AVEncCommonMeanBitRate, kbps * 1000);
            let mut info = MFT_INPUT_STREAM_INFO::default();
            mft.GetInputStreamInfo(input, &mut info)?;
            mft.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            mft.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
            let mut t = Self {
                mft,
                _activation: activation,
                gpu,
                events,
                requests: 0,
                input,
                output,
                info,
                stamp: 0,
                bitrate: kbps,
                mux: Packetizer::new(f),
                format: f,
                hardware,
            };
            t.header();
            Ok(t)
        }
    }

    fn header(&mut self) {
        unsafe {
            if let Ok(t) = self.mft.GetOutputCurrentType(self.output) {
                if let Ok(n @ 1..=65536) = t.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) {
                    let mut data = vec![0; n as usize];
                    if t.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut data, None)
                        .is_ok()
                    {
                        let _ = self.mux.sequence_header(&data);
                    }
                }
            }
        }
    }

    /// One output request per HaveOutput. Keep surplus NeedInput credits for
    /// later, rather than filling an opaque multi-frame driver queue.
    fn wait(&mut self, input: bool, deadline: Instant) -> WinResult<()> {
        let Some(events) = &self.events else {
            return Ok(());
        };
        while Instant::now() < deadline {
            if input && self.requests > 0 {
                self.requests -= 1;
                return Ok(());
            }
            let evt = match unsafe { events.GetEvent(MF_EVENT_FLAG_NO_WAIT) } {
                Ok(e) => e,
                Err(e) if e.code() == MF_E_NO_EVENTS_AVAILABLE => {
                    std::thread::sleep(Duration::from_micros(500));
                    continue;
                }
                Err(e) => return Err(e),
            };
            unsafe { evt.GetStatus()?.ok()? };
            let kind = unsafe { evt.GetType()? };
            if kind == METransformNeedInput.0 as u32 {
                self.requests = self.requests.saturating_add(1);
            }
            if kind == METransformHaveOutput.0 as u32 {
                if input {
                    return Err(E_FAIL.into());
                }
                return Ok(());
            }
        }
        Err(E_FAIL.into())
    }
    fn read_output(&mut self) -> WinResult<Option<Vec<u8>>> {
        unsafe {
            let info = self.mft.GetOutputStreamInfo(self.output)?;
            let caller = info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32 == 0;
            let supplied = if caller {
                let s = MFCreateSample()?;
                let len = if info.cbSize == 0 {
                    MAX_UNIT as u32
                } else {
                    info.cbSize
                };
                s.AddBuffer(&memory(len, info.cbAlignment)?)?;
                Some(s)
            } else {
                None
            };
            let mut out = MFT_OUTPUT_DATA_BUFFER {
                dwStreamID: self.output,
                pSample: ManuallyDrop::new(supplied),
                ..Default::default()
            };
            let mut status = 0;
            let result = self
                .mft
                .ProcessOutput(0, std::slice::from_mut(&mut out), &mut status);
            // The ABI uses ManuallyDrop for both returned interface pointers.
            // Take exactly one reference on success and on every failure.
            let sample = ManuallyDrop::take(&mut out.pSample);
            drop(ManuallyDrop::take(&mut out.pEvents));
            if let Err(e) = result {
                if e.code() == MF_E_TRANSFORM_STREAM_CHANGE {
                    let t = self.mft.GetOutputAvailableType(self.output, 0)?;
                    if t.GetGUID(&MF_MT_SUBTYPE)? != codec(self.format) {
                        return Err(E_FAIL.into());
                    }
                    self.mft.SetOutputType(self.output, &t, 0)?;
                    self.header();
                    return Ok(None);
                }
                return Err(e);
            }
            let Some(sample) = sample else {
                return Ok(None);
            };
            let buf = sample.ConvertToContiguousBuffer()?;
            let mut len = 0;
            let mut ptr = null_mut();
            buf.Lock(&mut ptr, None, Some(&mut len))?;
            if ptr.is_null() || len == 0 || len as usize > MAX_UNIT {
                let _ = buf.Unlock();
                return Err(E_FAIL.into());
            }
            let data = std::slice::from_raw_parts(ptr, len as usize).to_vec();
            buf.Unlock()?;
            Ok(Some(data))
        }
    }
    fn encode(&mut self, pixels: &[u8], key: bool, kbps: u32) -> WinResult<Frame> {
        let deadline =
            Instant::now() + Duration::from_millis(if self.stamp == 0 { 900 } else { 400 });
        self.wait(true, deadline)?;
        if kbps.abs_diff(self.bitrate) > self.bitrate / 10
            && set(&self.mft, &CODECAPI_AVEncCommonMeanBitRate, kbps * 1000)
        {
            self.bitrate = kbps;
        }
        if key && self.stamp != 0 {
            set(&self.mft, &CODECAPI_AVEncVideoForceKeyFrame, 1u32);
        }
        let buf = if let Some(gpu) = &self.gpu {
            gpu.buffer(self.format, pixels)?
        } else {
            fill(pixels, self.info)?
        };
        unsafe {
            let sample = MFCreateSample()?;
            sample.AddBuffer(&buf)?;
            sample.SetSampleTime(self.stamp * 10_000_000 / 60)?;
            sample.SetSampleDuration(10_000_000 / 60)?;
            self.mft.ProcessInput(self.input, &sample, 0)?;
        }
        self.stamp += 1;
        for _ in 0..8 {
            self.wait(false, deadline)?;
            if let Some(bytes) = self.read_output()? {
                if self.stamp == 1 {
                    self.header();
                }
                if let Some(frame) = self
                    .mux
                    .picture(&bytes, self.hardware)
                    .map_err(|_| windows::core::Error::from(E_FAIL))?
                {
                    if key && !frame.sync {
                        return Err(E_FAIL.into());
                    }
                    return Ok(frame);
                }
            }
        }
        Err(E_FAIL.into())
    }
}

struct Candidate {
    activation: IMFActivate,
    format: Format,
    hardware: bool,
    gpu: bool,
}
pub struct Encoder {
    active: Option<Transform>,
    choices: std::collections::VecDeque<Candidate>,
    device: ID3D11Device,
}
impl Encoder {
    pub fn new(device: &ID3D11Device, format: Format) -> Result<Self> {
        let mut choices = std::collections::VecDeque::new();
        // Respect Media Foundation's local merit order for the available
        // vendor drivers. The final fallback is the system H.264 encoder.
        for (hevc, hardware) in [(true, true), (false, true), (false, false)] {
            if hevc && !format.hevc {
                continue;
            }
            let f = Format { hevc, ..format };
            for activation in enumerate(f, hardware).unwrap_or_default() {
                if hardware {
                    choices.push_back(Candidate {
                        activation: activation.clone(),
                        format: f,
                        hardware,
                        gpu: true,
                    });
                }
                choices.push_back(Candidate {
                    activation,
                    format: f,
                    hardware,
                    gpu: false,
                });
            }
        }
        if choices.is_empty() {
            return Err(Error::Media);
        }
        Ok(Self {
            active: None,
            choices,
            device: device.clone(),
        })
    }
    pub fn encode(&mut self, data: &[u8], key: bool, kbps: u32) -> Result<Frame> {
        let kbps = kbps.clamp(500, 30_000);
        loop {
            if self.active.is_none() {
                let c = self.choices.pop_front().ok_or(Error::Media)?;
                let device = c.gpu.then_some(&self.device);
                self.active =
                    Transform::open(c.activation, c.format, c.hardware, device, kbps).ok();
            }
            if let Some(t) = &mut self.active {
                if let Ok(frame) = t.encode(data, key, kbps) {
                    return Ok(frame);
                }
                self.active = None;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nearview_core::wire::{Geometry, Kind};
    #[test]
    fn shared_context_enables_thread_protection_on_a_headless_d3d_device() {
        use windows::Win32::{Foundation::HMODULE, Graphics::Direct3D::D3D_DRIVER_TYPE_WARP};
        let _apartment = super::super::Com::enter().unwrap();
        let (mut device, mut context) = (None, None);
        unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_WARP,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )
            .unwrap();
        }
        let lock: ID3D11Multithread = context.unwrap().cast().unwrap();
        Gpu::protect_context(&device.unwrap()).unwrap();
        assert!(unsafe { lock.GetMultithreadProtected() }.as_bool());
    }

    #[test]
    fn installed_software_encoder_produces_a_real_v3_configuration_and_pictures() {
        let _apartment = super::super::Com::enter().unwrap();
        let _platform = Media::enter().unwrap();
        let format = Format {
            view: Geometry::new(1, 640, 360).unwrap(),
            hevc: false,
            mbps: 10,
            preset: None,
        };
        let candidates = enumerate(format, false).unwrap();
        if candidates.is_empty() {
            // Minimal Server and N editions can lack the optional encoder.
            eprintln!("No H.264 software MFT installed on this runner");
            return;
        }
        let mut frame = vec![128u8; 640 * 360 * 3 / 2];
        frame[..640 * 360].fill(48);
        let mut encoder = candidates
            .into_iter()
            .find_map(|a| Transform::open(a, format, false, None, 3500).ok())
            .expect("Open a low-latency NV12 to H.264 MFT");
        for id in 1..=5 {
            let x = (id * 28) as usize;
            for row in 28..56 {
                frame[row * 640 + x..row * 640 + x + 28].fill(208);
            }
            let result = encoder
                .encode(&frame, id == 1, 3500)
                .expect("Real software H.264 encode");
            assert!(!result.hardware);
            if id == 1 {
                assert!(result.sync && result.config.is_some());
            }
            let packets = result.wire(1, id).unwrap();
            assert_eq!(packets.last().unwrap().kind, Kind::Picture);
            for p in packets {
                assert!(p.encode().is_ok());
            }
        }
        println!("Validated five pictures from the Windows H.264 MFT");
    }
}
