//! Media Foundation can return Annex B or length-prefixed NAL units.
//! Strip configuration from video and always send four-byte network lengths.
use crate::screen::Monitor;
use nearview_core::{
    media::Config,
    quality::{Preset, Status},
    wire::{Geometry, Kind, Packet, MAX_UNIT},
    Error, Result,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Format {
    pub view: Geometry,
    pub preset: Option<Preset>,
    pub mbps: u8,
    pub hevc: bool,
}
impl Format {
    pub fn fit(m: &Monitor, generation: u64, preset: Option<Preset>, hevc: bool) -> Result<Self> {
        let (w, h) = (m.bounds.width as u16, m.bounds.height as u16);
        let (width, height) = if let Some(choice) = preset {
            choice.fitted(w, h)?
        } else {
            // The frozen Accepted message remains inside the v2 rectangle.
            let scale = (1920. / f64::from(w)).min(1080. / f64::from(h)).min(1.);
            let even = |n| ((f64::from(n) * scale / 2.).round() as u16) * 2;
            (even(w), even(h))
        };
        let view = Geometry::new(generation, width, height)?;
        Ok(Self {
            view,
            preset,
            mbps: preset.map_or(10, Preset::ceiling),
            hevc,
        })
    }

    pub fn report(&self, m: &Monitor, session: u64) -> Result<Packet> {
        let preset = self.preset.ok_or(Error::State)?;
        let mut body = vec![preset as u8];
        for n in [
            m.bounds.width as u16,
            m.bounds.height as u16,
            self.view.width,
            self.view.height,
        ] {
            body.extend(n.to_be_bytes());
        }
        body.extend([self.mbps, if preset == Preset::DataSaver { 0 } else { 1 }]);
        Status::decode(self.view.generation, &body)?;
        Packet::new(Kind::QualityStatus, session, self.view.generation, body)
    }
}

pub fn nv12(bgra: &[u8], size: Geometry, output: &mut Vec<u8>) -> Result<()> {
    use yuv::{
        bgra_to_yuv_nv12, BufferStoreMut::Borrowed, YuvBiPlanarImageMut, YuvConversionMode,
        YuvRange, YuvStandardMatrix,
    };
    let (w, h) = (u32::from(size.width), u32::from(size.height));
    let pixels = (w * h) as usize;
    if pixels * 4 != bgra.len() {
        return Err(Error::Media);
    }
    output.resize(pixels + pixels / 2, 0);
    let (y, uv) = output.split_at_mut(pixels);
    let mut target = YuvBiPlanarImageMut {
        y_plane: Borrowed(y),
        y_stride: w,
        uv_plane: Borrowed(uv),
        uv_stride: w,
        width: w,
        height: h,
    };
    bgra_to_yuv_nv12(
        &mut target,
        bgra,
        w * 4,
        YuvRange::Limited,
        YuvStandardMatrix::Bt709,
        YuvConversionMode::Balanced,
    )
    .map_err(|_| Error::Media)
}

fn lengths(mut bytes: &[u8], size: usize) -> Result<Vec<&[u8]>> {
    let mut parts = Vec::new();
    while !bytes.is_empty() {
        let (len, body) = bytes.split_at_checked(size).ok_or(Error::Media)?;
        let n = len.iter().fold(0usize, |a, b| (a << 8) + usize::from(*b));
        if n == 0 || parts.len() == 1024 {
            return Err(Error::Media);
        }
        let (part, remaining) = body.split_at_checked(n).ok_or(Error::Media)?;
        parts.push(part);
        bytes = remaining;
    }
    Ok(parts)
}
fn annex(bytes: &[u8]) -> Result<Vec<&[u8]>> {
    let mut parts = Vec::new();
    let mut zeros = 0;
    let mut first = None;
    for (i, &b) in bytes.iter().enumerate() {
        if b == 0 {
            zeros += 1;
            continue;
        }
        if b == 1 && zeros >= 2 {
            if let Some(begin) = first {
                if i - zeros <= begin || parts.len() >= 1023 {
                    return Err(Error::Media);
                }
                parts.push(&bytes[begin..i - zeros]);
            } else if i != zeros {
                return Err(Error::Media);
            }
            first = Some(i + 1);
        }
        zeros = 0;
    }
    let start = first.ok_or(Error::Media)?;
    if start >= bytes.len() - zeros {
        return Err(Error::Media);
    }
    parts.push(&bytes[start..bytes.len() - zeros]);
    Ok(parts)
}

#[derive(Clone)]
pub struct Frame {
    pub config: Option<Vec<u8>>,
    pub sync: bool,
    pub data: Vec<u8>,
    pub format: Format,
    pub hardware: bool,
}
impl Frame {
    pub fn wire(self, session: u64, id: u64) -> Result<Vec<Packet>> {
        let mut list = vec![];
        if let Some(bytes) = self.config {
            list.push(Packet::new(Kind::Config, session, id, bytes)?);
        }
        let mut body = Vec::with_capacity(9 + self.data.len());
        body.extend(id.to_be_bytes());
        body.push(u8::from(self.sync));
        body.extend(self.data);
        list.push(Packet::new(Kind::Picture, session, id, body)?);
        Ok(list)
    }
}

pub struct Packetizer {
    format: Format,
    sets: [Vec<u8>; 3],
    dirty: bool,
    length: usize,
}
impl Packetizer {
    pub fn new(format: Format) -> Self {
        Self {
            format,
            sets: Default::default(),
            dirty: true,
            length: 4,
        }
    }
    fn tag(&self, data: &[u8]) -> Result<u8> {
        let header = *data.first().ok_or(Error::Media)?;
        if header & 128 != 0 || self.format.hevc && data.len() < 2 {
            return Err(Error::Media);
        }
        Ok(if self.format.hevc {
            (header >> 1) & 63
        } else {
            header & 31
        })
    }
    fn parameter(&mut self, data: &[u8]) -> Result<bool> {
        let n = self.tag(data)?;
        let slot = match (self.format.hevc, n) {
            (true, 32..=34) => n - 32,
            (false, 7..=8) => n - 7,
            _ => return Ok(false),
        } as usize;
        if !(3..=4096).contains(&data.len()) {
            return Err(Error::Media);
        }
        if self.sets[slot] != data {
            self.sets[slot] = data.to_vec();
            self.dirty = true;
        }
        Ok(true)
    }
    // Some drivers expose sequence headers only as AVCDecoderConfigurationRecord
    // or HEVCDecoderConfigurationRecord on their negotiated output media type.
    pub fn sequence_header(&mut self, bytes: &[u8]) -> Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        if bytes.len() > 65_536 {
            return Err(Error::Media);
        }
        if bytes[0] != 1 {
            for nal in annex(bytes).or_else(|_| lengths(bytes, 4))? {
                self.parameter(nal)?;
            }
            return Ok(());
        }
        let hevc = self.format.hevc;
        let at = if hevc { 21 } else { 4 };
        self.length = usize::from(bytes.get(at).ok_or(Error::Media)? & 3) + 1;
        let mut pos = at + 1;
        let mut read = |n: usize| -> Result<&[u8]> {
            let part = bytes.get(pos..pos + n).ok_or(Error::Media)?;
            pos += n;
            Ok(part)
        };
        let groups = if hevc { read(1)?[0] } else { 2 };
        for group in 0..groups {
            let count = if hevc {
                let header = read(3)?;
                u16::from_be_bytes([header[1], header[2]])
            } else {
                u16::from(read(1)?[0] & if group == 0 { 31 } else { 255 })
            };
            if count > 64 {
                return Err(Error::Media);
            }
            for _ in 0..count {
                let size = read(2)?;
                let n = u16::from_be_bytes([size[0], size[1]]);
                self.parameter(read(n as usize)?)?;
            }
        }
        Ok(())
    }
    fn config(&self) -> Result<Vec<u8>> {
        let f = self.format;
        let mut b = vec![1, if f.hevc { 3 } else { 1 }];
        b.extend(f.view.width.to_be_bytes());
        b.extend(f.view.height.to_be_bytes());
        b.extend([60, f.mbps, 0, 1]);
        for set in &self.sets[..if f.hevc { 3 } else { 2 }] {
            b.extend((set.len() as u16).to_be_bytes());
            b.extend(set);
        }
        Config::decode(&b, f.view, nearview_core::wire::capability::CURRENT)?;
        Ok(b)
    }

    pub fn picture(&mut self, bytes: &[u8], hardware: bool) -> Result<Option<Frame>> {
        if bytes.is_empty() || bytes.len() > MAX_UNIT {
            return Err(Error::Media);
        }
        let units = lengths(bytes, self.length).or_else(|_| annex(bytes))?;
        let mut data = Vec::with_capacity(bytes.len());
        let (mut sync, mut vcl) = (false, false);
        for unit in units {
            if self.parameter(unit)? {
                continue;
            }
            let tag = self.tag(unit)?;
            match (self.format.hevc, tag) {
                (true, 0..=31) => {
                    vcl = true;
                    sync |= matches!(tag, 19 | 20);
                }
                (false, 1 | 5) => {
                    vcl = true;
                    sync |= tag == 5;
                }
                (false, 6 | 9 | 12) | (true, 35 | 38..=40) => {}
                _ => return Err(Error::Media),
            }
            data.extend((unit.len() as u32).to_be_bytes());
            data.extend(unit);
        }
        if !vcl {
            return Ok(None);
        }
        if data.len() > MAX_UNIT {
            return Err(Error::Media);
        }
        if self.dirty && !sync {
            return Ok(None);
        }
        let config = if self.dirty {
            Some(self.config()?)
        } else {
            None
        };
        self.dirty = false;
        Ok(Some(Frame {
            format: self.format,
            hardware,
            sync,
            config,
            data,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen::{Bounds, Rotation};
    use nearview_core::{media::Picture, wire::capability};
    pub fn monitor() -> Monitor {
        Monitor {
            id: 1,
            primary: true,
            adapter: 0,
            output: 0,
            dpi: 144,
            rotation: Rotation::Normal,
            bounds: Bounds::edges(0, 0, 3456, 2234).unwrap(),
        }
    }
    fn verify(hevc: bool, header: &[u8], sample: &[u8]) {
        let format = Format::fit(&monitor(), 5, Some(Preset::SharpText), hevc).unwrap();
        let mut mux = Packetizer::new(format);
        mux.sequence_header(header).unwrap();
        let packets = mux
            .picture(sample, true)
            .unwrap()
            .unwrap()
            .wire(7, 1)
            .unwrap();
        assert_eq!(packets.len(), 2);
        let config = Config::decode(&packets[0].body, format.view, capability::CURRENT).unwrap();
        assert_eq!(config.hevc(), hevc);
        let pic = Picture::decode(packets[1].clone(), hevc, false).unwrap();
        assert!(pic.sync && pic.annex_b.starts_with(&[0, 0, 0, 1]));
    }
    #[test]
    fn avcc_and_annex_b_roundtrip_through_the_production_viewer() {
        verify(
            false,
            &[],
            &[
                0, 0, 0, 1, 103, 100, 0, 51, 0, 0, 1, 104, 1, 2, 0, 0, 0, 1, 101, 88,
            ],
        );
        verify(
            false,
            &[
                1, 100, 0, 51, 255, 225, 0, 4, 103, 100, 0, 51, 1, 0, 3, 104, 1, 2,
            ],
            &[0, 0, 0, 2, 101, 88],
        );
        verify(
            true,
            &[0, 0, 1, 64, 1, 9, 0, 0, 1, 66, 1, 9, 0, 0, 1, 68, 1, 9],
            &[0, 0, 1, 38, 1, 9],
        );
    }
    #[test]
    fn rejects_truncated_headers_bad_lengths_and_unconfigured_pictures() {
        let format = Format::fit(&monitor(), 5, None, false).unwrap();
        let mut mux = Packetizer::new(format);
        for buf in [&[1, 1, 1, 1, 1][..], &[1, 1], &[0, 0, 1], &[0, 0, 0, 4, 10]] {
            assert!(mux.sequence_header(buf).is_err());
        }
        assert!(mux.picture(&[0, 0, 1, 101, 88], true).is_err());
    }
    #[test]
    fn sharp_motion_uses_native_fit_including_on_an_active_pointer_lane() {
        let f = Format::fit(&monitor(), 5, Some(Preset::SharpText), false).unwrap();
        assert_eq!((f.view.width, f.view.height), (2476, 1600));
        let p = f.report(&monitor(), 3).unwrap();
        assert_eq!(Status::decode(5, &p.body).unwrap().coded, f.view);
        let initial = Format::fit(&monitor(), 1, None, false).unwrap();
        assert!(initial.view.width <= 1920 && initial.view.height <= 1080);
    }
    #[test]
    fn limited_range_bt709_nv12_plane_sizes_and_levels() {
        let view = Geometry::new(1, 64, 64).unwrap();
        let mut out = vec![];
        for (v, y) in [(0, 16), (255, 235)] {
            nv12(&vec![v; 64 * 64 * 4], view, &mut out).unwrap();
            assert_eq!(out.len(), 64 * 64 * 3 / 2);
            assert!(out[..4096].iter().all(|b| b.abs_diff(y) <= 1));
            assert!(out[4096..].iter().all(|b| b.abs_diff(128) <= 1));
        }
    }
}
