//! Ordered, grant-scoped input. Keys and pointer buttons share a single LIFO
//! release order. Sticky state is just a held USB modifier, never a UI-only flag.
use crate::{
    pairing::HostPlatform,
    trackpad::{Mapper, Operation, Trackpad},
    wire::{Kind, Packet, Reader},
    Error, Result,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Control {
    Key(u16),
    Button(u8),
}

impl Control {
    pub fn valid(self) -> bool {
        matches!(self, Self::Key(4..=56|58..=69|73..=82|224..=231)|Self::Button(1..=3))
    }
    pub fn modifier(self) -> bool {
        matches!(self, Self::Key(224..=231))
    }
}

#[derive(Clone, Eq, PartialEq)]
pub enum Action {
    Change(Control, bool),
    Text(String),
    Absolute(u32, u32),
    Relative(i64, i64),
    Scroll(i64, i64),
}

impl Action {
    pub fn kind(&self) -> Kind {
        match self {
            Self::Change(..) | Self::Text(_) => Kind::Input,
            _ => Kind::Motion,
        }
    }
    fn valid(&self) -> bool {
        match self {
            Self::Change(control, _) => control.valid(),
            Self::Text(value) => {
                !value.is_empty() && value.len() <= 1024 && !value.chars().any(char::is_control)
            }
            Self::Absolute(x, y) => *x <= 1_000_000 && *y <= 1_000_000,
            Self::Relative(x, y) | Self::Scroll(x, y) => {
                x.unsigned_abs() <= 1 << 42 && y.unsigned_abs() <= 1 << 42
            }
        }
    }
    pub fn packet(&self, session: u64, grant: u64, geometry: u64, id: u64) -> Result<Packet> {
        if grant == 0 || geometry == 0 || !self.valid() {
            return Err(Error::Malformed);
        }
        let mut body = grant.to_be_bytes().to_vec();
        body.extend_from_slice(&geometry.to_be_bytes());
        match self {
            Self::Change(Control::Key(k), down) => {
                body.push(1);
                body.extend_from_slice(&k.to_be_bytes());
                body.push(*down as u8);
            }
            Self::Change(Control::Button(b), down) => body.extend_from_slice(&[2, *b, *down as u8]),
            Self::Text(value) => {
                body.push(3);
                body.extend_from_slice(&(value.len() as u16).to_be_bytes());
                body.extend_from_slice(value.as_bytes());
            }
            Self::Absolute(x, y) => {
                body.push(4);
                body.extend_from_slice(&x.to_be_bytes());
                body.extend_from_slice(&y.to_be_bytes());
            }
            Self::Relative(x, y) | Self::Scroll(x, y) => {
                body.push(if matches!(self, Self::Relative(..)) {
                    5
                } else {
                    6
                });
                body.extend_from_slice(&x.to_be_bytes());
                body.extend_from_slice(&y.to_be_bytes());
            }
        }
        Packet::new(self.kind(), session, id, body)
    }
    pub fn decode(packet: &Packet, grant: u64, geometry: u64) -> Result<Self> {
        let mut r = Reader(&packet.body);
        if r.id()? != grant || r.id()? != geometry {
            return Err(Error::ViewOnly);
        }
        let action = match r.u8()? {
            1 => Self::Change(Control::Key(r.u16()?), r.bit()?),
            2 => Self::Change(Control::Button(r.u8()?), r.bit()?),
            3 => {
                let n = r.u16()?;
                Self::Text(
                    std::str::from_utf8(r.take(n.into())?)
                        .map_err(|_| Error::Malformed)?
                        .into(),
                )
            }
            4 => Self::Absolute(r.u32()?, r.u32()?),
            5 => Self::Relative(
                i64::from_be_bytes(r.array()?),
                i64::from_be_bytes(r.array()?),
            ),
            6 => Self::Scroll(
                i64::from_be_bytes(r.array()?),
                i64::from_be_bytes(r.array()?),
            ),
            _ => return Err(Error::Malformed),
        };
        r.finish()?;
        if !action.valid() || action.kind() != packet.kind {
            return Err(Error::Malformed);
        }
        Ok(action)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Cutoff {
    Disconnect,
    Background,
    Pause,
    HostStop,
    ScreenLock,
    Revoke,
    Geometry,
    SendFailed,
}

#[derive(Clone, Default)]
pub struct Ledger {
    held: Vec<Control>,
    totals: [(i64, i64); 2],
}
impl Ledger {
    pub fn held(&self) -> &[Control] {
        &self.held
    }
    pub fn apply(&mut self, action: &Action) -> Result<()> {
        if !action.valid() {
            return Err(Error::Malformed);
        }
        match action {
            Action::Change(key, true) => {
                if self.held.contains(key) || self.held.len() >= 32 {
                    return Err(Error::State);
                }
                self.held.push(*key);
            }
            Action::Change(key, false) => {
                let pos = self
                    .held
                    .iter()
                    .position(|held| held == key)
                    .ok_or(Error::State)?;
                self.held.remove(pos);
            }
            Action::Text(_) if !self.held.is_empty() => return Err(Error::State),
            Action::Relative(x, y) | Action::Scroll(x, y) => {
                let index = usize::from(matches!(action, Action::Scroll(..)));
                let (px, py) = self.totals[index];
                if x.abs_diff(px) > 1 << 20 || y.abs_diff(py) > 1 << 20 {
                    return Err(Error::Malformed);
                }
                self.totals[index] = (*x, *y);
            }
            _ => {}
        }
        Ok(())
    }
    pub fn cutoff(&mut self, _why: Cutoff) -> Vec<Control> {
        self.totals = Default::default();
        self.held.drain(..).rev().collect()
    }
}

/// No external UI can grant a session. Only a validated host grant on its
/// authenticated channel can feed this sender. An epoch fences delayed UI jobs.
#[derive(Default)]
pub struct Sender {
    session: u64,
    geometry: u64,
    grant: u64,
    last: u64,
    paused: bool,
    ledger: Ledger,
    pad: Mapper,
    pad_host: Option<HostPlatform>,
    challenge: u64,
    motion: [(f64, f64); 2],
}
impl Sender {
    pub fn new(session: u64, geometry: u64) -> Result<Self> {
        if session == 0 || geometry == 0 {
            return Err(Error::State);
        }
        Ok(Self {
            session,
            geometry,
            ..Self::default()
        })
    }
    pub fn change_geometry(&mut self, next: u64) -> Result<Vec<Control>> {
        if next == 0 || next == self.geometry {
            return Err(Error::State);
        }
        self.geometry = next;
        Ok(self.cutoff(Cutoff::Geometry))
    }
    pub fn authorized(&self) -> bool {
        self.grant != 0
    }
    pub fn interactive(&self) -> bool {
        self.authorized() && !self.paused
    }
    pub fn matches(&self, grant: u64) -> bool {
        self.interactive() && self.grant == grant
    }
    pub fn set_input_enabled(&mut self, enabled: bool) -> Result<Packet> {
        if !self.authorized() {
            return Err(Error::ViewOnly);
        }
        if enabled == self.interactive() {
            return Err(Error::State);
        }
        let next = self.last.checked_add(1).ok_or(Error::State)?;
        let mut body = self.grant.to_be_bytes().to_vec();
        body.extend(self.geometry.to_be_bytes());
        body.push(enabled as u8);
        let packet = Packet::new(Kind::ViewerInput, self.session, next, body)?;
        self.last = next;
        self.paused = !enabled;
        self.ledger.cutoff(Cutoff::Pause);
        self.pad.clear(Cutoff::Pause);
        self.motion = Default::default();
        Ok(packet)
    }
    pub fn held(&self) -> &[Control] {
        self.ledger.held()
    }
    pub fn receive(&mut self, packet: &Packet) -> Result<Option<Packet>> {
        if packet.session != self.session {
            return Err(Error::State);
        }
        let mut r = Reader(&packet.body);
        let value = r.id()?;
        match packet.kind {
            Kind::Grant | Kind::PausedGrant => {
                if self.authorized() || r.id()? != self.geometry {
                    return Err(Error::State);
                }
                r.finish()?;
                self.grant = value;
                self.paused = packet.kind == Kind::PausedGrant;
                self.challenge = 0;
            }
            Kind::Revoke => {
                r.finish()?;
                if self.grant == value {
                    self.cutoff(Cutoff::Revoke);
                }
            }
            Kind::Challenge => {
                r.finish()?;
                if self.authorized() && packet.id > self.challenge {
                    self.challenge = packet.id;
                    return Packet::new(
                        Kind::Heartbeat,
                        self.session,
                        packet.id,
                        packet.body.clone(),
                    )
                    .map(Some);
                }
            }
            _ => return Err(Error::Unsupported),
        }
        Ok(None)
    }
    /// Validate the complete shortcut before transmitting any edge. The owner
    /// must call cutoff(SendFailed) and close the link on a partial write.
    pub fn batch(&mut self, actions: &[Action]) -> Result<Vec<Packet>> {
        if !self.interactive() {
            return Err(Error::ViewOnly);
        }
        if actions.is_empty() || actions.len() > 64 {
            return Err(Error::Malformed);
        }
        let mut ledger = self.ledger.clone();
        let mut id = self.last;
        let mut out = Vec::with_capacity(actions.len());
        for action in actions {
            // A key or hardware button must never release an edge owned
            // by a semantic gesture. Its motion remains on the pointer lane.
            if self.pad.active() && !matches!(action, Action::Relative(..) | Action::Absolute(..)) {
                return Err(Error::State);
            }
            ledger.apply(action)?;
            id = id.checked_add(1).ok_or(Error::State)?;
            out.push(action.packet(self.session, self.grant, self.geometry, id)?);
        }
        self.ledger = ledger;
        self.last = id;
        Ok(out)
    }
    pub fn chord(&mut self, keys: &[u16]) -> Result<Vec<Packet>> {
        if keys.is_empty() || keys.len() > 5 {
            return Err(Error::State);
        }
        let (last, modifiers) = keys.split_last().ok_or(Error::Malformed)?;
        if Control::Key(*last).modifier() || modifiers.iter().any(|k| !Control::Key(*k).modifier())
        {
            return Err(Error::Malformed);
        }
        if self
            .held()
            .iter()
            .any(|held| !matches!(held,Control::Key(n) if modifiers.contains(n)))
            || modifiers
                .iter()
                .enumerate()
                .any(|(i, k)| modifiers[..i].contains(k))
        {
            return Err(Error::State);
        }
        let temporary: Vec<_> = keys
            .iter()
            .map(|k| Control::Key(*k))
            .filter(|k| !self.held().contains(k))
            .collect();
        let actions: Vec<_> = temporary
            .iter()
            .map(|k| Action::Change(*k, true))
            .chain(temporary.iter().rev().map(|k| Action::Change(*k, false)))
            .collect();
        self.batch(&actions)
    }
    /// Retain fractional deltas until a fixed-point tick is due. Never
    /// advance the local total if authentication or validation fails.
    pub fn delta(&mut self, dx: f64, dy: f64, scroll: bool) -> Result<Vec<Packet>> {
        if !self.interactive() {
            return Err(Error::ViewOnly);
        }
        let i = usize::from(scroll);
        let (x, y) = self.motion[i];
        let next = (x + 64. * dx, y + 64. * dy);
        if !next.0.is_finite() || !next.1.is_finite() {
            return Err(Error::Malformed);
        }
        let totals = (next.0.round() as i64, next.1.round() as i64);
        let packets = if (x.round() as i64, y.round() as i64) == totals {
            Vec::new()
        } else {
            let action = if scroll {
                Action::Scroll(totals.0, totals.1)
            } else {
                Action::Relative(totals.0, totals.1)
            };
            self.batch(&[action])?
        };
        self.motion[i] = next;
        Ok(packets)
    }
    pub fn trackpad(
        &mut self,
        host: Option<HostPlatform>,
        gesture: Trackpad,
    ) -> Result<Vec<Packet>> {
        if !self.interactive() {
            return Err(Error::ViewOnly);
        }
        let platform = host.ok_or(Error::Unsupported)?;
        if self.ledger.held() != self.pad.held() || self.pad_host.is_some_and(|p| p != platform) {
            return Err(Error::State);
        }
        let mut pad = self.pad.clone();
        let mut ledger = self.ledger.clone();
        for operation in pad.apply(platform, gesture)? {
            if let Operation::Edge(key, down) = operation {
                ledger.apply(&Action::Change(key, down))?
            }
        }
        let next = self.last.checked_add(1).ok_or(Error::State)?;
        let mut body = self.grant.to_be_bytes().to_vec();
        body.extend(self.geometry.to_be_bytes());
        body.extend(gesture.encode()?);
        let packet = Packet::new(Kind::Input, self.session, next, body)?;
        self.last = next;
        self.ledger = ledger;
        self.pad = pad;
        self.pad_host = Some(platform);
        Ok(vec![packet])
    }
    pub fn release_held(&mut self) -> Result<Vec<Packet>> {
        let mut out = if let Some(cancel) = self.pad.cancel() {
            self.trackpad(self.pad_host, cancel)?
        } else {
            vec![]
        };
        let actions: Vec<_> = self
            .held()
            .iter()
            .rev()
            .map(|k| Action::Change(*k, false))
            .collect();
        if !actions.is_empty() {
            out.extend(self.batch(&actions)?);
        }
        Ok(out)
    }
    pub fn cutoff(&mut self, why: Cutoff) -> Vec<Control> {
        self.motion = Default::default();
        self.grant = 0;
        self.paused = false;
        self.challenge = 0;
        self.pad.clear(why);
        self.ledger.cutoff(why)
    }
}
