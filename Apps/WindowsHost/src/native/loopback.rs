//! Use the shared render endpoint only. Never enumerate a microphone.
use super::{input::desktop_available, Com};
use crate::{audio::RATE, stream::Listen};
use nearview_core::{Error, Result};
use windows::Win32::{
    Media::Audio::*,
    System::Com::{CoCreateInstance, CLSCTX_ALL},
};

pub struct Loopback {
    tap: IAudioCaptureClient,
    device: IAudioClient,
    _apartment: Com,
}
impl Loopback {
    pub fn open() -> Result<Self> {
        let apartment = Com::enter()?;
        if !desktop_available() {
            return Err(Error::ViewOnly);
        }
        unsafe {
            let endpoints: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
                    .map_err(|_| Error::Media)?;
            let render = endpoints
                .GetDefaultAudioEndpoint(eRender, eConsole)
                .map_err(|_| Error::Media)?;
            let device: IAudioClient = render
                .Activate(CLSCTX_ALL, None)
                .map_err(|_| Error::Media)?;
            let format = WAVEFORMATEX {
                wFormatTag: WAVE_FORMAT_PCM as u16,
                nChannels: 2,
                nSamplesPerSec: RATE,
                nAvgBytesPerSec: RATE * 4,
                nBlockAlign: 4,
                wBitsPerSample: 16,
                cbSize: 0,
            };
            device
                .Initialize(
                    AUDCLNT_SHAREMODE_SHARED,
                    AUDCLNT_STREAMFLAGS_LOOPBACK
                        | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                        | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                    300_000,
                    0,
                    &format,
                    None,
                )
                .map_err(|_| Error::Media)?;
            let tap = device.GetService().map_err(|_| Error::Media)?;
            device.Start().map_err(|_| Error::Media)?;
            Ok(Self {
                tap,
                device,
                _apartment: apartment,
            })
        }
    }
}
impl Listen for Loopback {
    fn read(&mut self, samples: &mut Vec<i16>) -> Result<bool> {
        if !desktop_available() {
            return Err(Error::ViewOnly);
        }
        samples.clear();
        unsafe {
            if self.tap.GetNextPacketSize().map_err(|_| Error::Media)? == 0 {
                return Ok(false);
            }
            let (mut p, mut frames, mut flags) = (std::ptr::null_mut(), 0, 0);
            self.tap
                .GetBuffer(&mut p, &mut frames, &mut flags, None, None)
                .map_err(|_| Error::Media)?;
            if frames == 0 {
                return Ok(false);
            }
            let silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
            if frames > RATE || !silent && (p.is_null() || !p.cast::<i16>().is_aligned()) {
                let _ = self.tap.ReleaseBuffer(frames);
                return Err(Error::Media);
            }
            let len = frames as usize * 2;
            if silent {
                samples.resize(len, 0)
            } else {
                // WASAPI holds the requested two-channel PCM16 buffer until ReleaseBuffer.
                samples.extend_from_slice(std::slice::from_raw_parts(p.cast::<i16>(), len));
            }
            self.tap.ReleaseBuffer(frames).map_err(|_| Error::Media)?;
        }
        Ok(true)
    }
}
impl Drop for Loopback {
    fn drop(&mut self) {
        unsafe {
            let _ = self.device.Stop();
        }
    }
}
