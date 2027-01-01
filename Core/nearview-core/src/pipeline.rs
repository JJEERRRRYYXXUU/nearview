//! Optional feedback negotiated after the frozen capability exchange.
use crate::{
    wire::{Kind, Packet, Reader},
    Error, Result,
};

pub const OFFER: u64 = 0x4e56_5049_5045_0100;
/// Only the first host pipeline reply can advertise additional buttons.
/// Keep the viewer offer unchanged for hosts predating this extension.
pub const MIDDLE_BUTTON_REPLY: u64 = OFFER | 2;
pub fn supports_middle_button(id: u64) -> bool {
    id & !1 == MIDDLE_BUTTON_REPLY
}
pub const MOVE_BYTES: usize = 25;

/// Some paths accept a local send but deliver almost no datagrams. Compare
/// one-second rates on the existing feedback clock, never by retrying a move.
#[derive(Default)]
pub(crate) struct PointerDelivery {
    poor_since: Option<u64>,
}

impl PointerDelivery {
    pub fn degraded(&mut self, offered: u16, applied: u16, active: bool, now: u64) -> bool {
        if !active || offered < 12 || applied.saturating_mul(4) >= offered {
            self.poor_since = None;
            return false;
        }
        let start = *self.poor_since.get_or_insert(now);
        now.saturating_sub(start) >= 400_000_000
    }
}

/// The connection scopes the session, and the random grant scopes geometry.
/// Deltas are cumulative 1/64 point totals. Never send edges or scroll here.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Movement {
    pub absolute: bool,
    pub token: u64,
    pub sequence: u32,
    pub barrier: u32,
    pub x: i32,
    pub y: i32,
}
impl Movement {
    pub fn from_motion(packet: &Packet, barrier: u64) -> Option<Self> {
        if packet.kind != Kind::Motion {
            return None;
        }
        let mut r = Reader(&packet.body);
        let token = r.id().ok()?;
        r.id().ok()?;
        let tag = r.u8().ok()?;
        let mut axis = || match tag {
            4 => i32::try_from(r.u32().ok()?).ok(),
            5 => i32::try_from(r.u64().ok()? as i64).ok(),
            _ => None,
        };
        let movement = Self {
            absolute: tag == 4,
            token,
            sequence: packet.id.try_into().ok()?,
            barrier: barrier.try_into().ok()?,
            x: axis()?,
            y: axis()?,
        };
        r.finish().ok()?;
        movement.valid().then_some(movement)
    }
    fn valid(self) -> bool {
        self.token != 0
            && self.sequence > self.barrier
            && (!self.absolute || [self.x, self.y].iter().all(|n| (0..=1_000_000).contains(n)))
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let tag = r.u8()?;
        let m = Self {
            absolute: tag == 4,
            token: r.id()?,
            sequence: r.u32()?,
            barrier: r.u32()?,
            x: r.u32()? as i32,
            y: r.u32()? as i32,
        };
        r.finish()?;
        if !matches!(tag, 4 | 5) || !m.valid() {
            return Err(Error::Malformed);
        }
        Ok(m)
    }
    pub fn wire(self) -> [u8; MOVE_BYTES] {
        let mut b = [0; MOVE_BYTES];
        b[0] = if self.absolute { 4 } else { 5 };
        b[1..9].copy_from_slice(&self.token.to_be_bytes());
        b[9..13].copy_from_slice(&self.sequence.to_be_bytes());
        b[13..17].copy_from_slice(&self.barrier.to_be_bytes());
        b[17..21].copy_from_slice(&self.x.to_be_bytes());
        b[21..].copy_from_slice(&self.y.to_be_bytes());
        b
    }
}

/// A connection uses one increasing event sequence, including after a grant
/// change. The host additionally checks the current grant and stream fence.
#[derive(Default)]
pub struct Newest {
    last: u32,
}
impl Newest {
    pub fn accept(&mut self, bytes: &[u8]) -> bool {
        let Ok(m) = Movement::decode(bytes) else {
            return false;
        };
        if m.sequence <= self.last {
            return false;
        }
        self.last = m.sequence;
        true
    }
}

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct Sample {
    pub datagram: bool,
    pub queue: u8,
    pub stage_us: u32,
    pub stale: u32,
    pub fps: u16,
    pub kbps: u32,
    pub pointer_hz: u16,
}
impl Sample {
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        if r.u8()? != 1 {
            return Err(Error::Unsupported);
        }
        let s = Self {
            datagram: r.bit()?,
            queue: r.u8()?,
            stage_us: r.u32()?,
            stale: r.u32()?,
            fps: r.u16()?,
            kbps: r.u32()?,
            pointer_hz: r.u16()?,
        };
        r.finish()?;
        if s.queue > 2
            || s.stage_us > 5_000_000
            || s.fps > 240
            || s.kbps > 1_000_000
            || s.pointer_hz > 1000
        {
            return Err(Error::Malformed);
        }
        Ok(s)
    }
    pub fn wire(self) -> Vec<u8> {
        let mut b = vec![1, self.datagram as u8, self.queue];
        b.extend(self.stage_us.to_be_bytes());
        b.extend(self.stale.to_be_bytes());
        b.extend(self.fps.to_be_bytes());
        b.extend(self.kbps.to_be_bytes());
        b.extend(self.pointer_hz.to_be_bytes());
        b
    }
}
#[derive(Clone, Copy)]
pub struct Cursor {
    pub x: u32,
    pub y: u32,
    pub width: u16,
    pub height: u16,
    pub through: u32,
}
impl Cursor {
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let c = Self {
            x: r.u32()?,
            y: r.u32()?,
            width: r.u16()?,
            height: r.u16()?,
            through: r.u32()?,
        };
        r.finish()?;
        if c.x > 1_000_000
            || c.y > 1_000_000
            || !(1..=16384).contains(&c.width)
            || !(1..=16384).contains(&c.height)
        {
            return Err(Error::Malformed);
        }
        Ok(c)
    }
}

#[test]
fn fallback_requires_sustained_low_delivery_during_real_motion() {
    let mut lane = PointerDelivery::default();
    assert!(!lane.degraded(60, 0, false, 0));
    assert!(!lane.degraded(5, 0, true, 1_000_000_000));
    assert!(!lane.degraded(60, 12, true, 1_500_000_000));
    assert!(!lane.degraded(60, 48, true, 2_000_000_000));
    assert!(!lane.degraded(60, 0, true, 2_500_000_000));
    assert!(!lane.degraded(60, 0, true, 2_750_000_000));
    assert!(lane.degraded(60, 0, true, 3_000_000_000));
}
