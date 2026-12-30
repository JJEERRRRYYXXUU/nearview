//! Structural media validation and reference-chain tracking. No decoder, renderer
//! or audio device is linked here. Native clients receive Annex B NAL units.
use crate::{
    wire::{capability, Geometry, Kind, Packet, Reader, MAX_UNIT},
    Error, Result,
};

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Config {
    pub generation: u64,
    pub preset: u8,
    pub width: u16,
    pub height: u16,
    pub fps: u8,
    pub mbps: u8,
    pub full_range: bool,
    pub parameter_sets: Vec<Vec<u8>>,
}
fn nal_type(data: &[u8], hevc: bool) -> Result<u8> {
    let header = *data.first().ok_or(Error::Malformed)?;
    if header & 128 != 0 || (hevc && data.len() < 2) {
        return Err(Error::Malformed);
    }
    Ok(if hevc {
        (header >> 1) & 63
    } else {
        header & 31
    })
}
const START: [u8; 4] = [0, 0, 0, 1];
impl Config {
    pub fn hevc(&self) -> bool {
        self.preset >= 2
    }
    pub fn decode(bytes: &[u8], view: Geometry, flags: u16) -> Result<Self> {
        let mut r = Reader(bytes);
        if r.u8()? != 1 {
            return Err(Error::Unsupported);
        }
        let preset = r.u8()?;
        let hevc = preset >= 2;
        let width = r.u16()?;
        let height = r.u16()?;
        let fps = r.u8()?;
        let mbps = r.u8()?;
        let full_range = r.bit()?;
        if preset > 3
            || r.u8()? != 1
            || !matches!(fps, 30 | 60)
            || !matches!(mbps, 6 | 10 | 15 | 20 | 30)
            || width != view.width
            || height != view.height
            || flags & capability::REQUIRED != capability::REQUIRED
            || (hevc && flags & capability::HEVC == 0)
            || (full_range && flags & capability::FULL_RANGE == 0)
        {
            return Err(Error::Unsupported);
        }
        let kinds: &[u8] = if hevc { &[32, 33, 34] } else { &[7, 8] };
        let mut parameter_sets = Vec::new();
        for &kind in kinds {
            let len = r.u16()?;
            if !(3..=4096).contains(&len) {
                return Err(Error::Malformed);
            }
            let set = r.take(len as usize)?;
            if nal_type(set, hevc)? != kind {
                return Err(Error::Malformed);
            }
            if !hevc && kind == 7 {
                let blocks = u32::from(width).div_ceil(16) * u32::from(height).div_ceil(16);
                if set.len() < 4
                    || !matches!(set[1], 66 | 77 | 100)
                    || set[3] > 52
                    || ((blocks > 8192 || blocks * u32::from(fps) > 245760) && set[3] < 42)
                {
                    return Err(Error::Unsupported);
                }
            }
            parameter_sets.push(set.to_vec());
        }
        r.finish()?;
        Ok(Self {
            generation: view.generation,
            preset,
            width,
            height,
            fps,
            mbps,
            full_range,
            parameter_sets,
        })
    }
    pub fn codec_data(&self) -> (Vec<u8>, Vec<u8>) {
        let mut first = Vec::new();
        let mut second = Vec::new();
        for (i, set) in self.parameter_sets.iter().enumerate() {
            let dest = if self.hevc() || i == 0 {
                &mut first
            } else {
                &mut second
            };
            dest.extend_from_slice(&START);
            dest.extend_from_slice(set);
        }
        (first, second)
    }
}

#[derive(Clone)]
pub struct Picture {
    pub id: u64,
    pub sequence: u64,
    pub sync: bool,
    pub source_ns: Option<u64>,
    pub annex_b: Vec<u8>,
}
impl Picture {
    pub fn decode(packet: Packet, hevc: bool, timed: bool) -> Result<Self> {
        if packet.kind
            != if timed {
                Kind::TimedPicture
            } else {
                Kind::Picture
            }
            || packet.id == 0
            || packet.id >= i64::MAX as u64
        {
            return Err(Error::Malformed);
        }
        let mut r = Reader(&packet.body);
        let source_ns = if timed { Some(r.id()?) } else { None };
        let sequence = r.id()?;
        let sync = r.bit()?;
        if !(5..=MAX_UNIT).contains(&r.0.len()) {
            return Err(Error::Malformed);
        }
        let mut idr = false;
        let mut vcl = false;
        let mut count = 0;
        let mut annex_b = Vec::with_capacity(r.0.len());
        while !r.0.is_empty() {
            count += 1;
            if count > 1024 {
                return Err(Error::Malformed);
            }
            let len = r.u32()? as usize;
            let unit = r.take(len)?;
            let tag = nal_type(unit, hevc)?;
            if hevc {
                if !matches!(tag,0..=31|35|38..=40) {
                    return Err(Error::Malformed);
                }
                idr |= matches!(tag, 19 | 20);
                vcl |= tag < 32;
            } else {
                if !matches!(tag, 1 | 5 | 6 | 9 | 12) {
                    return Err(Error::Malformed);
                }
                idr |= tag == 5;
                vcl |= matches!(tag, 1 | 5);
            }
            annex_b.extend_from_slice(&START);
            annex_b.extend_from_slice(unit);
        }
        if !vcl || idr != sync {
            return Err(Error::Malformed);
        }
        Ok(Self {
            id: packet.id,
            sequence,
            sync,
            source_ns,
            annex_b,
        })
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Decision {
    Decode,
    Skip,
    RequestIdr,
}
#[derive(Default)]
pub struct Continuity {
    last: u64,
    last_request: Option<u64>,
    ready: bool,
}
impl Continuity {
    pub fn invalidate(&mut self) {
        self.ready = false;
    }
    pub fn request(&mut self, now: u64) -> Decision {
        self.invalidate();
        if self
            .last_request
            .is_some_and(|t| now.saturating_sub(t) < 250_000_000)
        {
            return Decision::Skip;
        }
        self.last_request = Some(now);
        Decision::RequestIdr
    }
    pub fn receive(&mut self, seq: u64, sync: bool, now: u64) -> Decision {
        if seq <= self.last {
            return Decision::Skip;
        }
        if seq - self.last != 1 {
            self.invalidate();
        }
        self.last = seq;
        self.ready |= sync;
        if self.ready {
            Decision::Decode
        } else {
            self.request(now)
        }
    }
}

#[derive(Clone)]
pub struct AudioBlock {
    pub sequence: u64,
    pub timestamp: u64,
    pub opus: Vec<u8>,
    pub reset: bool,
}

#[derive(Default)]
pub struct AudioClock {
    last: u64,
    stamp: u64,
    arrival: u64,
    best: Option<i128>,
    stable_late: u8,
    reset: bool,
}
impl AudioClock {
    pub(crate) fn invalidate(&mut self) {
        self.reset = true;
    }
    pub fn accept(&mut self, packet: Packet, now: u64, wan: bool) -> Result<Option<AudioBlock>> {
        if packet.kind != Kind::Opus || packet.id <= self.last {
            return Err(Error::Malformed);
        }
        let mut r = Reader(&packet.body);
        let timestamp = r.id()?;
        if timestamp <= self.stamp || !(1..=1275).contains(&r.0.len()) {
            return Err(Error::Malformed);
        }
        let transit = i128::from(now) - i128::from(timestamp);
        let gap = now.saturating_sub(self.arrival);
        let source_gap = timestamp - self.stamp;
        let paced = self.last != 0
            && (5_000_000..=18_000_000).contains(&gap)
            && (5_000_000..=18_000_000).contains(&source_gap);
        // The clocks have different epochs and drift. Age the floor by up to
        // 20 us per paced 10 ms packet, never by the length of a network stall.
        let age = if paced { 20_000 } else { 0 };
        let baseline = transit.min(self.best.unwrap_or(transit) + age);
        self.best = Some(baseline);
        self.reset |= packet.id - self.last != 1 || (self.stamp != 0 && source_gap > 80_000_000);
        self.last = packet.id;
        self.stamp = timestamp;
        self.arrival = now;
        if transit - baseline > if wan { 40_000_000 } else { 60_000_000 } {
            // Match the Apple receiver. A path migration can permanently raise
            // transit time. Only a sustained cadence at both ends distinguishes
            // a new floor from a stale burst released by reliable transport.
            self.reset = true;
            self.stable_late = if paced { self.stable_late + 1 } else { 0 };
            if self.stable_late < 6 {
                return Ok(None);
            }
            self.best = Some(transit);
        }
        self.stable_late = 0;
        Ok(Some(AudioBlock {
            sequence: packet.id,
            timestamp,
            opus: r.0.to_vec(),
            reset: std::mem::take(&mut self.reset),
        }))
    }
}

/// A single slot *after* decode. Dropping an encoded dependency instead would
/// corrupt future P frames. The video client uses a separate IDR gate above.
#[derive(Default)]
pub struct Latest<T> {
    slot: Option<T>,
    newest: u64,
    drops: u32,
}
impl<T> Latest<T> {
    pub fn submit(&mut self, id: u64, frame: T) -> bool {
        if id <= self.newest {
            self.drops = self.drops.saturating_add(1);
            return false;
        }
        self.newest = id;
        if self.slot.replace(frame).is_some() {
            self.drops = self.drops.saturating_add(1);
        }
        true
    }
    pub fn take(&mut self) -> Option<T> {
        self.slot.take()
    }
    pub fn drops(&self) -> u32 {
        self.drops
    }
}
