//! NVW1, the common envelope used over the authenticated, ordered QUIC streams.
//! The framing byte is independent of ALPN. Never scan ahead after an error.
use crate::{Error, Result};
use std::ops::RangeInclusive;

pub const HEADER: usize = 28;
pub const MAX_READ: usize = 65_536;
pub const MAX_UNIT: usize = 4_194_304;

macro_rules! kinds {
    ($($name:ident=$n:literal => $range:expr),+ $(,)?) => {
        #[derive(Debug,Clone,Copy,Eq,PartialEq)]
        #[repr(u8)]
        pub enum Kind { $($name=$n),+ }
        impl TryFrom<u8> for Kind {
            type Error=Error;
            fn try_from(value:u8)->Result<Self>{match value{ $($n=> Ok(Kind::$name),)+ _=>Err(Error::Unsupported)}}
        }
        impl Kind {
            pub fn size(self)->RangeInclusive<usize> {match self { $(Self::$name=>$range,)+ }}
        }
    }
}

kinds! {
    Hello=1=>2..=2, View=2=>12..=12, Config=3=>16..=12_320, Picture=4=>14..=MAX_UNIT+9,
    Ack=5=>1..=1, Probe=6=>8..=8, Echo=7=>24..=24, Refresh=8=>0..=0, Close=9=>0..=0,
    Grant=10=>16..=16, Challenge=11=>8..=8, Heartbeat=12=>8..=8, Input=13=>17..=1043,
    Motion=14=>17..=1043, Release=15=>0..=0, Revoke=16=>8..=8, Geometry=17=>12..=12,
    MetricsProbe=18=>26..=26, MetricsEcho=19=>42..=42, TimedPicture=20=>22..=MAX_UNIT+17,
    Accepted=21=>14..=14, AudioJoin=22=>0..=0, Opus=23=>9..=1283, FeatureStats=24=>36..=36,
    TextConsent=25=>8..=8, TextPayload=26=>17..=262_160, PathStats=27=>24..=24,
    FeedbackJoin=28=>0..=0, Sharing=29=>8..=8, EndSharing=30=>0..=0, AudioStats=31=>55..=55,
    DisplayInventory=32=>16..=481, SelectDisplay=33=>4..=4, DisplaySwitched=34=>10..=10,
    SelectQuality=35=>1..=1, QualityStatus=36=>11..=11, PictureReady=37=>0..=0,
    ViewerInput=38=>17..=17, Pipeline=39=>19..=19, Cursor=40=>16..=16, PausedGrant=41=>16..=16,
}

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub enum Sender {
    Host,
    Viewer,
}
#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub enum Channel {
    Primary,
    Feedback,
    Audio,
}

impl Kind {
    pub fn feedback(self) -> bool {
        matches!(self as u8, 6 | 7 | 10..=16 | 18 | 19 | 24 | 27 | 30..=35 | 37..=41)
    }
    pub fn channel(self, separate_feedback: bool) -> Channel {
        if matches!(self, Self::AudioJoin | Self::Opus) {
            Channel::Audio
        } else if self == Self::FeedbackJoin || (separate_feedback && self.feedback()) {
            Channel::Feedback
        } else {
            Channel::Primary
        }
    }
    pub fn from(self, sender: Sender) -> bool {
        match self as u8 {
            9 | 24..=29 | 31 | 39 => true,
            1 | 5 | 6 | 8 | 12..=15 | 18 | 22 | 33 | 35 | 37 | 38 => sender == Sender::Viewer,
            _ => sender == Sender::Host,
        }
    }
}

/// A fallible cursor so that all payload decoders share strict size and boolean rules.
pub(crate) struct Reader<'a>(pub(crate) &'a [u8]);
impl<'a> Reader<'a> {
    pub(crate) fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let (value, rest) = self.0.split_at_checked(n).ok_or(Error::Malformed)?;
        self.0 = rest;
        Ok(value)
    }
    pub(crate) fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        self.take(N)?.try_into().map_err(|_| Error::Malformed)
    }
    pub(crate) fn u8(&mut self) -> Result<u8> {
        Ok(self.array::<1>()?[0])
    }
    pub(crate) fn bit(&mut self) -> Result<bool> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(Error::Malformed),
        }
    }
    pub(crate) fn u16(&mut self) -> Result<u16> {
        Ok(u16::from_be_bytes(self.array()?))
    }
    pub(crate) fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes(self.array()?))
    }
    pub(crate) fn u64(&mut self) -> Result<u64> {
        Ok(u64::from_be_bytes(self.array()?))
    }
    pub(crate) fn id(&mut self) -> Result<u64> {
        let x = self.u64()?;
        if x == 0 {
            Err(Error::Malformed)
        } else {
            Ok(x)
        }
    }
    pub(crate) fn finish(self) -> Result<()> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(Error::Malformed)
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Header {
    pub kind: Kind,
    pub session: u64,
    pub id: u64,
    pub length: usize,
}
impl Header {
    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        if r.take(5)? != b"NVW1\x01" {
            return Err(Error::Malformed);
        }
        let kind = Kind::try_from(r.u8()?)?;
        if r.u16()? != 0 {
            return Err(Error::Malformed);
        }
        let value = Self {
            kind,
            session: r.id()?,
            id: r.id()?,
            length: r.u32()? as usize,
        };
        r.finish()?;
        if !kind.size().contains(&value.length) {
            return Err(Error::Malformed);
        }
        Ok(value)
    }
    pub fn validate_route(
        self,
        sender: Sender,
        channel: Channel,
        feedback: bool,
        session: u64,
    ) -> Result<()> {
        if self.session != session
            || !self.kind.from(sender)
            || self.kind.channel(feedback) != channel
        {
            return Err(Error::State);
        }
        Ok(())
    }
}

#[derive(Clone, Eq, PartialEq)]
pub struct Packet {
    pub kind: Kind,
    pub session: u64,
    pub id: u64,
    pub body: Vec<u8>,
}
impl std::fmt::Debug for Packet {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Packet")
            .field("kind", &self.kind)
            .field("size", &self.body.len())
            .finish_non_exhaustive()
    }
}
impl Packet {
    pub fn new(kind: Kind, session: u64, id: u64, body: impl Into<Vec<u8>>) -> Result<Self> {
        let packet = Self {
            kind,
            session,
            id,
            body: body.into(),
        };
        packet.validate()?;
        Ok(packet)
    }
    fn validate(&self) -> Result<()> {
        use Kind::*;
        if self.session == 0 || self.id == 0 || !self.kind.size().contains(&self.body.len()) {
            return Err(Error::Malformed);
        }
        match self.kind {
            Hello | View | Accepted | AudioJoin | FeedbackJoin | Sharing | EndSharing
                if self.id != 1 =>
            {
                Err(Error::Malformed)
            }
            Probe | Echo | MetricsProbe | MetricsEcho if Reader(&self.body).id()? != self.id => {
                Err(Error::Malformed)
            }
            _ => Ok(()),
        }
    }
    pub fn encode(&self) -> Result<Vec<u8>> {
        self.validate()?;
        let mut bytes = Vec::with_capacity(HEADER + self.body.len());
        bytes.extend_from_slice(b"NVW1\x01");
        bytes.extend_from_slice(&[self.kind as u8, 0, 0]);
        bytes.extend_from_slice(&self.session.to_be_bytes());
        bytes.extend_from_slice(&self.id.to_be_bytes());
        bytes.extend_from_slice(&(self.body.len() as u32).to_be_bytes());
        bytes.extend_from_slice(&self.body);
        Ok(bytes)
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let h = Header::parse(r.take(HEADER)?)?;
        let body = r.take(h.length)?;
        r.finish()?;
        Self::new(h.kind, h.session, h.id, body)
    }
}

/// Keeps at most one incomplete frame. Subsequent reads on a rejected stream fail closed.
#[derive(Default)]
pub struct Framer {
    pending: Vec<u8>,
    header: Option<Header>,
    failed: bool,
    route: Option<(Sender, Channel, bool, u64)>,
}
impl Framer {
    pub fn routed(sender: Sender, channel: Channel, feedback: bool, session: u64) -> Self {
        Self {
            route: Some((sender, channel, feedback, session)),
            ..Default::default()
        }
    }
    pub fn retained(&self) -> usize {
        self.pending.len()
    }
    pub fn push(&mut self, mut bytes: &[u8]) -> Result<Vec<Packet>> {
        if self.failed {
            return Err(Error::State);
        }
        self.failed = true;
        if bytes.len() > MAX_READ {
            return Err(Error::Malformed);
        }
        let mut output = Vec::new();
        while !bytes.is_empty() {
            let limit = self.header.map_or(HEADER, |h| h.length);
            let count = bytes.len().min(limit - self.pending.len());
            self.pending.extend_from_slice(&bytes[..count]);
            bytes = &bytes[count..];
            if self.pending.len() < limit {
                break;
            }
            if self.header.is_none() {
                let h = Header::parse(&self.pending)?;
                if let Some((sender, channel, feedback, session)) = self.route {
                    h.validate_route(sender, channel, feedback, session)?;
                }
                self.pending.clear();
                self.header = Some(h);
                if h.length != 0 {
                    continue;
                }
            }
            let h = self.header.take().ok_or(Error::State)?;
            output.push(Packet::new(
                h.kind,
                h.session,
                h.id,
                std::mem::take(&mut self.pending),
            )?);
        }
        self.failed = false;
        Ok(output)
    }
    pub fn finish(&self) -> Result<()> {
        if self.failed || self.header.is_some() || !self.pending.is_empty() {
            Err(Error::Malformed)
        } else {
            Ok(())
        }
    }
}

pub mod capability {
    pub const H264: u16 = 1;
    pub const HEVC: u16 = 2;
    pub const FULL_RANGE: u16 = 4;
    pub const BT709: u16 = 8;
    pub const INPUT: u16 = 16;
    pub const METRICS: u16 = 32;
    pub const OVERLAY: u16 = 0x40;
    pub const AUDIO: u16 = 0x80;
    pub const CLIPBOARD: u16 = 0x100;
    pub const REFINE: u16 = 0x200;
    pub const IDLE: u16 = 0x400;
    pub const PATH_STATS: u16 = 0x800;
    pub const FEEDBACK: u16 = 0x1000;
    pub const VIA_OVERLAY: u16 = 0x2000;
    pub const SESSION: u16 = 0x4000;
    pub const REQUIRED: u16 = H264 | BT709;
    pub const LEGACY: u16 = 0x3f;
    pub const MULTI_DISPLAY_V1: u16 = 0x8000;
    pub const CURRENT: u16 = 0x7fff | MULTI_DISPLAY_V1;
}
use capability::*;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Revision {
    V1,
    V2,
    V3,
}
impl Revision {
    pub fn alpn(self) -> &'static [u8] {
        match self {
            Self::V1 => b"nearview/1",
            Self::V2 => b"nearview/2",
            Self::V3 => b"nearview/3",
        }
    }
    pub fn from_alpn(alpn: &[u8]) -> Result<Self> {
        [Self::V3, Self::V2, Self::V1]
            .into_iter()
            .find(|v| v.alpn() == alpn)
            .ok_or(Error::Unsupported)
    }
    pub fn offer(self, flags: u16) -> u16 {
        flags
            & match self {
                Self::V1 => LEGACY,
                // v3 is its own authenticated transport ALPN. It cannot be
                // enabled on a classic connection by setting a feature bit.
                Self::V2 | Self::V3 => CURRENT,
            }
    }
    pub fn capabilities(self, bytes: &[u8]) -> Result<u16> {
        let mut r = Reader(bytes);
        let raw = r.u16()?;
        r.finish()?;
        if (self == Self::V1 && raw & !LEGACY != 0) || raw & REQUIRED != REQUIRED {
            return Err(Error::Unsupported);
        }
        Ok(self.offer(raw))
    }
    pub fn negotiate(
        self,
        offered: u16,
        supported: u16,
        hevc: bool,
        full_range: bool,
    ) -> Result<u16> {
        let common = self.offer(offered) & supported;
        let mut required = REQUIRED;
        if hevc {
            required |= HEVC;
        }
        if full_range {
            required |= FULL_RANGE;
        }
        if self == Self::V1 {
            required |= offered & METRICS;
        }
        if common & required != required {
            return Err(Error::Unsupported);
        }
        Ok(common)
    }
    pub fn reply(self, session: u64, geometry: Geometry, selected: u16) -> Result<Packet> {
        if geometry.width > 1920 || geometry.height > 1080 {
            return Err(Error::Unsupported);
        }
        let mut body = geometry.encode()?;
        let kind = if self == Self::V1 {
            Kind::View
        } else {
            body.extend_from_slice(&self.capabilities(&selected.to_be_bytes())?.to_be_bytes());
            Kind::Accepted
        };
        Packet::new(kind, session, 1, body)
    }
    pub fn parse_reply(self, p: &Packet, offered: u16) -> Result<(Geometry, u16)> {
        p.validate()?;
        let selected = match (self, p.kind) {
            (Self::V1, Kind::View) => self.offer(offered),
            (Self::V2 | Self::V3, Kind::Accepted) => self.capabilities(&p.body[12..])?,
            _ => return Err(Error::Malformed),
        };
        if selected & REQUIRED != REQUIRED || selected & !self.offer(offered) != 0 {
            return Err(Error::Unsupported);
        }
        let view = Geometry::decode(&p.body[..12])?;
        if view.width > 1920 || view.height > 1080 {
            return Err(Error::Unsupported);
        }
        Ok((view, selected))
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Geometry {
    pub generation: u64,
    pub width: u16,
    pub height: u16,
}
impl Geometry {
    pub fn new(generation: u64, width: u16, height: u16) -> Result<Self> {
        if generation == 0
            || !(64..=1600).contains(&width.min(height))
            || width.max(height) > 2560
            || width & 1 != 0
            || height & 1 != 0
        {
            return Err(Error::Malformed);
        }
        Ok(Self {
            generation,
            width,
            height,
        })
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let value = Self::new(r.id()?, r.u16()?, r.u16()?)?;
        r.finish()?;
        Ok(value)
    }
    pub fn encode(&self) -> Result<Vec<u8>> {
        Self::new(self.generation, self.width, self.height)?;
        let mut v = self.generation.to_be_bytes().to_vec();
        v.extend_from_slice(&self.width.to_be_bytes());
        v.extend_from_slice(&self.height.to_be_bytes());
        Ok(v)
    }
}
