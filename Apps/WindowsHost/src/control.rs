//! Single writer for the platform event stream, including emergency ups.
//! A network message can pause a current grant, never create one.
use crate::{nonce, screen::Bounds};
use nearview_core::{
    approval::InteractiveLease,
    input::{Action, Control, Cutoff, Ledger},
    pairing::{HostPlatform, Pin},
    pipeline::{Cursor, Movement},
    trackpad::{Mapper, Operation, Trackpad},
    wire::{Kind, Packet},
    Error, Result,
};
use std::time::{Duration, Instant};

/// Reapproval is explicit after switching displays or replacing a connection.
/// The full endpoint ID is checked by the admission gate before binding.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Scope {
    pub generation: u64,
    pub connection: u64,
    pub peer: Pin,
    pub session: u64,
    pub geometry: u64,
    pub bounds: Bounds,
    pub dpi: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stroke {
    Edge(Control, bool),
    Scalar(char),
    Point(i32, i32),
    Move(i32, i32),
    Wheel(i32, i32),
}

/// The only interface that can reach SendInput. Never used by the media worker.
pub trait Sink: Send {
    fn permitted(&self) -> bool;
    fn post(&mut self, area: Bounds, stroke: Stroke) -> bool;
    fn position(&self) -> Option<(i32, i32)> {
        None
    }
}

// USB keyboard page to IBM PC Set 1 make codes. The high byte marks E0.
// Keep left/right Alt and Control distinct, independent of keyboard layout.
pub fn scan(usage: u16) -> Option<(u16, bool)> {
    let code = match usage {
        4..=29 => [
            0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, 0x31,
            0x18, 0x19, 0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c,
        ][(usage - 4) as usize],
        30..=39 => usage - 28,
        40..=56 => [
            0x1c, 0x01, 0x0e, 0x0f, 0x39, 0x0c, 0x0d, 0x1a, 0x1b, 0x2b, 0x2b, 0x27, 0x28, 0x29,
            0x33, 0x34, 0x35,
        ][(usage - 40) as usize],
        58..=67 => usage + 1,
        68 | 69 => usage + 19,
        73..=82 => [
            0xe052, 0xe047, 0xe049, 0xe053, 0xe04f, 0xe051, 0xe04d, 0xe04b, 0xe050, 0xe048,
        ][(usage - 73) as usize],
        224..=231 => {
            [0x1d, 0x2a, 0x38, 0xe05b, 0xe01d, 0x36, 0xe038, 0xe05c][(usage - 224) as usize]
        }
        _ => return None,
    };
    Some((code & 255, code > 255))
}

const PULSE: Duration = Duration::from_millis(250);
const TTL: Duration = Duration::from_secs(1);

struct Grant {
    token: u64,
    expires: Instant,
    challenge: Option<(Instant, u64, u64)>,
    echo: Option<Instant>,
    last: u64,
}

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    #[default]
    Viewing,
    Paused,
    Control,
}

pub struct Authority {
    sink: Box<dyn Sink>,
    scope: Option<Scope>,
    lease: InteractiveLease,
    grant: Option<Grant>,
    sequence: u64,
    ledger: Ledger,
    pad: Mapper,
    last_zoom: Option<Instant>,
    totals: [(i64, i64); 2],
    residual: [(i64, i64); 2],
    // A failed SendInput (e.g. secure desktop) cannot be claimed as a
    // successful release. Keep the key up for retry on the normal desktop.
    pending: Vec<(Bounds, Control)>,
    notices: Vec<Packet>,
    moved: bool,
}

impl Authority {
    pub fn new(sink: impl Sink + 'static) -> Self {
        Self {
            sink: Box::new(sink),
            scope: None,
            lease: InteractiveLease::default(),
            grant: None,
            sequence: 0,
            ledger: Ledger::default(),
            pad: Mapper::default(),
            last_zoom: None,
            totals: Default::default(),
            residual: Default::default(),
            pending: vec![],
            notices: vec![],
            moved: false,
        }
    }

    pub fn bind(&mut self, scope: Scope) {
        self.detach(Cutoff::Geometry);
        self.scope = Some(scope);
    }
    pub fn scope(&self) -> Option<Scope> {
        self.scope
    }
    pub fn mode(&self) -> Mode {
        if self.grant.is_none() {
            Mode::Viewing
        } else if self.lease.paused() {
            Mode::Paused
        } else {
            Mode::Control
        }
    }
    pub fn approve_local(&mut self, scope: Scope, now: Instant) -> Result<()> {
        self.retry_releases();
        if self.scope != Some(scope)
            || self.grant.is_some()
            || !self.pending.is_empty()
            || !self.sink.permitted()
            || self.notices.len() >= 8
        {
            return Err(Error::ViewOnly);
        }
        let token = nonce()?;
        let packet = Packet::new(
            Kind::Grant,
            scope.session,
            nonce()?,
            [token.to_be_bytes(), scope.geometry.to_be_bytes()].concat(),
        )?;
        if !self.lease.remember(scope.generation, scope.peer) {
            return Err(Error::State);
        }
        self.grant = Some(Grant {
            token,
            expires: now + TTL,
            challenge: None,
            echo: None,
            last: 0,
        });
        self.notices.push(packet);
        Ok(())
    }
    pub fn revoke(&mut self, why: Cutoff) {
        self.lease.forget();
        if let (Some(s), Some(g)) = (self.scope, self.grant.take()) {
            if let Ok(p) = Packet::new(Kind::Revoke, s.session, g.token, g.token.to_be_bytes()) {
                self.notices.push(p);
            }
        }
        self.release(why);
    }
    pub fn detach(&mut self, why: Cutoff) {
        self.revoke(why);
        self.scope = None;
        self.notices.clear();
    }
    fn release(&mut self, why: Cutoff) {
        self.pad.clear(why);
        self.totals = Default::default();
        self.residual = Default::default();
        self.moved = false;
        if let Some(s) = self.scope {
            self.pending
                .extend(self.ledger.cutoff(why).into_iter().map(|k| (s.bounds, k)));
        }
        self.retry_releases();
    }
    pub fn retry_releases(&mut self) {
        self.pending
            .retain(|&(area, k)| !self.sink.post(area, Stroke::Edge(k, false)));
    }
    pub fn pending_releases(&self) -> usize {
        self.pending.len()
    }

    fn current(&mut self, now: Instant) -> bool {
        let (Some(s), Some(g)) = (self.scope, &self.grant) else {
            return false;
        };
        if now >= g.expires || !self.lease.permits(s.generation, s.peer) || !self.sink.permitted() {
            self.revoke(Cutoff::Revoke);
            return false;
        }
        true
    }
    /// Called by an independent local clock, never driven by viewer packets.
    pub fn tick(&mut self, now: Instant) -> Result<Vec<Packet>> {
        self.retry_releases();
        if self.current(now) {
            let s = self.scope.ok_or(Error::State)?;
            let g = self.grant.as_mut().ok_or(Error::State)?;
            if let Some(at) = g.echo.take() {
                g.expires = at + TTL;
            }
            if g.challenge
                .is_none_or(|(at, _, _)| now.duration_since(at) >= PULSE)
            {
                self.sequence = self.sequence.checked_add(1).ok_or(Error::State)?;
                let challenge = nonce()?;
                g.challenge = Some((now, self.sequence, challenge));
                self.notices.push(Packet::new(
                    Kind::Challenge,
                    s.session,
                    self.sequence,
                    challenge.to_be_bytes(),
                )?);
            }
            if self.moved {
                self.moved = false;
                if let Some((x, y)) = self.sink.position() {
                    if let Some(Cursor {
                        x,
                        y,
                        width,
                        height,
                        through,
                    }) = s.bounds.cursor(x, y, g.last.min(u32::MAX as u64) as u32)
                    {
                        let mut b = x.to_be_bytes().to_vec();
                        b.extend(y.to_be_bytes());
                        b.extend(width.to_be_bytes());
                        b.extend(height.to_be_bytes());
                        b.extend(through.to_be_bytes());
                        self.notices
                            .push(Packet::new(Kind::Cursor, s.session, g.token, b)?);
                    }
                }
            }
        }
        Ok(std::mem::take(&mut self.notices))
    }

    pub fn pointer(&mut self, m: Movement, now: Instant) -> bool {
        let (Some(s), Some(g)) = (self.scope, &self.grant) else {
            return false;
        };
        if g.token != m.token || u64::from(m.barrier) > g.last || u64::from(m.sequence) <= g.last {
            return false;
        }
        let action = if m.absolute {
            Action::Absolute(m.x as u32, m.y as u32)
        } else {
            Action::Relative(m.x.into(), m.y.into())
        };
        action
            .packet(s.session, g.token, s.geometry, u64::from(m.sequence))
            .is_ok_and(|p| self.receive(&p, false, now))
    }

    pub fn receive(&mut self, p: &Packet, gestures: bool, now: Instant) -> bool {
        let Some(s) = self.scope else { return false };
        if p.session != s.session || !self.current(now) {
            return false;
        }
        if p.kind == Kind::Release {
            self.revoke(Cutoff::Background);
            return true;
        }
        let Some(g) = self.grant.as_mut() else {
            return false;
        };
        if p.kind == Kind::Heartbeat {
            if let Some((at, id, value)) = g.challenge {
                if p.id == id && p.body == value.to_be_bytes() && now >= at && now - at < PULSE {
                    g.echo = Some(at);
                    return true;
                }
            }
            return false;
        }
        if p.id <= g.last
            || p.body.len() < 17
            || p.body[..8] != g.token.to_be_bytes()
            || p.body[8..16] != s.geometry.to_be_bytes()
        {
            return false;
        }
        if p.kind == Kind::ViewerInput && p.body.len() == 17 && p.body[16] <= 1 {
            let pause = p.body[16] == 0;
            if self.lease.paused() == pause || !self.lease.set_paused(s.generation, s.peer, pause) {
                return false;
            }
            g.last = p.id;
            self.release(Cutoff::Pause);
            if !self.pending.is_empty() {
                self.revoke(Cutoff::SendFailed);
            }
            return true;
        }
        if self.lease.paused() {
            return false;
        }
        let result = if p.kind == Kind::Input && p.body[16] == 7 {
            if !gestures || self.ledger.held() != self.pad.held() {
                return false;
            }
            let Ok(gesture) = Trackpad::decode(&p.body[16..]) else {
                return false;
            };
            let Ok(plan) = self.pad.apply_at(HostPlatform::Windows, gesture, now) else {
                return false;
            };
            // A slow desktop or a queued control reader can compress even
            // correctly spaced arrivals. Pace from the actual final Ctrl-up.
            let zoom = matches!(gesture, Trackpad::TrackpadPinch { .. }) && !plan.is_empty();
            if zoom
                && self
                    .last_zoom
                    .is_some_and(|t| t.elapsed() < Duration::from_millis(100))
            {
                Ok(())
            } else {
                let sent = plan.into_iter().try_for_each(|op| match op {
                    Operation::Edge(k, d) => self.inject(s, Action::Change(k, d)),
                    Operation::Wheel(x, y) => self.post(s, Stroke::Wheel(x, y)),
                    _ => Err(Error::Unsupported),
                });
                if zoom {
                    self.last_zoom = Some(Instant::now());
                }
                sent
            }
        } else {
            let Ok(action) = Action::decode(p, g.token, s.geometry) else {
                return false;
            };
            if self.pad.active() && !matches!(action, Action::Relative(..) | Action::Absolute(..)) {
                return false;
            }
            self.inject(s, action)
        };
        if result.is_err() {
            self.revoke(Cutoff::SendFailed);
            return false;
        }
        if let Some(g) = self.grant.as_mut() {
            g.last = p.id;
        }
        true
    }
    fn post(&mut self, s: Scope, stroke: Stroke) -> Result<()> {
        if self
            .grant
            .as_ref()
            .is_none_or(|g| Instant::now() >= g.expires)
            || !self.sink.permitted()
            || !self.sink.post(s.bounds, stroke)
        {
            Err(Error::ViewOnly)
        } else {
            Ok(())
        }
    }
    fn inject(&mut self, s: Scope, action: Action) -> Result<()> {
        let mut next = self.ledger.clone();
        next.apply(&action)?;
        match action {
            Action::Change(k, down) => {
                // Record a down before making the native call. Retire an up
                // only after the API confirms it was delivered.
                if down {
                    self.ledger = next.clone();
                }
                self.post(s, Stroke::Edge(k, down))?;
            }
            Action::Text(text) => {
                for c in text.chars() {
                    self.post(s, Stroke::Scalar(c))?
                }
            }
            Action::Absolute(x, y) => {
                let (x, y) = s.bounds.point(x, y);
                self.post(s, Stroke::Point(x, y))?;
                self.moved = true;
            }
            Action::Relative(x, y) | Action::Scroll(x, y) => {
                let wheel = matches!(action, Action::Scroll(..));
                let i = usize::from(wheel);
                let (px, py) = self.totals[i];
                let (rx, ry) = self.residual[i];
                let (scale, div) = if wheel {
                    (5, 128)
                } else {
                    (i64::from(s.dpi), 96 * 64)
                };
                let (a, b) = ((x - px) * scale + rx, (y - py) * scale + ry);
                let (dx, dy) = ((a / div) as i32, (b / div) as i32);
                if (dx, dy) != (0, 0) {
                    let stroke = if wheel {
                        Stroke::Wheel(-dx, dy)
                    } else {
                        Stroke::Move(dx, dy)
                    };
                    self.post(s, stroke)?;
                    self.moved |= !wheel;
                }
                self.totals[i] = (x, y);
                self.residual[i] = (a % div, b % div);
            }
        }
        self.ledger = next;
        Ok(())
    }
}
impl Drop for Authority {
    fn drop(&mut self) {
        self.detach(Cutoff::HostStop);
        self.retry_releases();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nearview_core::{
        input::Sender,
        trackpad::{Direction, Phase, Snap},
    };
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct State {
        posted: Vec<Stroke>,
        blocked: bool,
        fail_at: Option<usize>,
        block_on_failure: bool,
    }
    #[derive(Clone, Default)]
    struct Fake(Arc<Mutex<State>>);
    impl Sink for Fake {
        fn permitted(&self) -> bool {
            !self.0.lock().unwrap().blocked
        }
        fn post(&mut self, _: Bounds, x: Stroke) -> bool {
            let mut s = self.0.lock().unwrap();
            if s.blocked {
                return false;
            }
            if s.fail_at == Some(s.posted.len()) {
                s.fail_at = None;
                s.blocked = s.block_on_failure;
                return false;
            }
            s.posted.push(x);
            true
        }
    }
    fn scope(n: u8) -> Scope {
        Scope {
            generation: 1,
            connection: n.into(),
            session: 23,
            peer: Pin::certificate(&[n]),
            geometry: 7,
            dpi: 96,
            bounds: Bounds::edges(-100, 20, 1820, 1100).unwrap(),
        }
    }
    fn grant() -> (Authority, Sender, Fake, Instant) {
        let os = Fake::default();
        let mut a = Authority::new(os.clone());
        let now = Instant::now();
        a.bind(scope(1));
        a.approve_local(scope(1), now).unwrap();
        let mut viewer = Sender::new(23, 7).unwrap();
        for n in a.tick(now).unwrap() {
            viewer.receive(&n).unwrap();
        }
        (a, viewer, os, now)
    }
    fn pad(a: &mut Authority, s: &mut Sender, g: Trackpad) -> bool {
        let p = s
            .trackpad(Some(HostPlatform::Windows), g)
            .unwrap()
            .remove(0);
        a.receive(&p, true, Instant::now())
    }
    fn pinch(phase: Phase, scale_delta: i32) -> Trackpad {
        Trackpad::TrackpadPinch {
            phase,
            scale_delta,
            velocity: 0,
        }
    }
    #[test]
    fn queued_pinch_packets_cannot_burst_or_leave_ctrl_held() {
        let (mut a, mut v, os, now) = grant();
        for i in 0..200 {
            let phase = if i == 0 { Phase::Began } else { Phase::Changed };
            let delta = if i % 2 == 0 { 500_000 } else { -500_000 };
            let p = v
                .trackpad(Some(HostPlatform::Windows), pinch(phase, delta))
                .unwrap()
                .remove(0);
            assert!(a.receive(&p, true, now));
            assert!(a.ledger.held().is_empty() && a.pad.held().is_empty());
        }
        assert!(pad(&mut a, &mut v, pinch(Phase::Ended, 0)));
        assert!(!a.pad.active());
        let ctrl = Control::Key(224);
        assert_eq!(
            os.0.lock().unwrap().posted,
            [
                Stroke::Edge(ctrl, true),
                Stroke::Wheel(0, 120),
                Stroke::Edge(ctrl, false)
            ]
        );
        assert_eq!(a.pending_releases(), 0);
    }
    #[test]
    fn pinch_sendinput_failure_releases_ctrl_or_blocks_reapproval_until_retry() {
        for index in 0..=2 {
            for block in [false, true] {
                let (mut a, mut v, os, now) = grant();
                {
                    let mut sink = os.0.lock().unwrap();
                    sink.fail_at = Some(index);
                    sink.block_on_failure = block;
                }
                assert!(!pad(&mut a, &mut v, pinch(Phase::Began, -500_000)));
                assert_eq!(a.mode(), Mode::Viewing);
                assert!(a.ledger.held().is_empty() && a.pad.held().is_empty());
                assert_eq!(a.pending_releases(), usize::from(block));
                if block {
                    assert!(a.approve_local(scope(1), now).is_err());
                    os.0.lock().unwrap().blocked = false;
                    a.retry_releases();
                }
                assert_eq!(a.pending_releases(), 0);
                let posted = &os.0.lock().unwrap().posted;
                assert_eq!(posted.last(), Some(&Stroke::Edge(Control::Key(224), false)));
                assert_eq!(
                    posted
                        .iter()
                        .filter(|x| matches!(x, Stroke::Wheel(0, -120)))
                        .count(),
                    usize::from(index == 2)
                );
            }
        }
    }
    #[test]
    fn every_accepted_hid_key_has_a_set_one_encoding() {
        for key in 0..=255 {
            assert_eq!(scan(key).is_some(), Control::Key(key).valid(), "{key}")
        }
        assert_eq!(scan(228), Some((0x1d, true)));
        assert_eq!(scan(227), Some((0x5b, true)));
        assert_eq!(scan(69), Some((0x58, false)));
        assert_eq!(scan(43), Some((15, false)));
    }
    #[test]
    fn stale_approvals_and_other_devices_have_no_authority() {
        let (mut a, mut v, os, now) = grant();
        let k = Control::Key(224);
        let press = v.batch(&[Action::Change(k, true)]).unwrap().remove(0);
        assert!(a.receive(&press, false, now));
        a.bind(scope(2));
        assert_eq!(a.mode(), Mode::Viewing);
        assert!(a.approve_local(scope(1), now).is_err());
        assert!(!a.receive(&press, false, now));
        a.approve_local(scope(2), now).unwrap();
        assert!(!a.receive(&press, false, now));
        a.detach(Cutoff::Disconnect);
        assert_eq!(
            os.0.lock().unwrap().posted,
            [Stroke::Edge(k, true), Stroke::Edge(k, false)]
        );
    }
    #[test]
    fn all_cutoffs_release_drag_keys_and_alt_tab_in_reverse_order() {
        for why in [
            Cutoff::HostStop,
            Cutoff::Revoke,
            Cutoff::Pause,
            Cutoff::Background,
            Cutoff::Geometry,
            Cutoff::Disconnect,
            Cutoff::SendFailed,
            Cutoff::ScreenLock,
        ] {
            let (mut a, mut v, os, now) = grant();
            let keys = [Control::Key(224), Control::Key(4), Control::Button(1)];
            for p in v.batch(&keys.map(|k| Action::Change(k, true))).unwrap() {
                assert!(a.receive(&p, true, now));
            }
            a.detach(why);
            assert_eq!(
                os.0.lock().unwrap().posted[3..],
                keys.map(|k| Stroke::Edge(k, false))
                    .into_iter()
                    .rev()
                    .collect::<Vec<_>>()
            );
            let (mut a, mut v, os, _) = grant();
            assert!(pad(
                &mut a,
                &mut v,
                Trackpad::SwitchWindow(Direction::Right, Phase::Began)
            ));
            a.revoke(why);
            assert_eq!(
                os.0.lock().unwrap().posted.last(),
                Some(&Stroke::Edge(Control::Key(226), false))
            );
        }
    }
    #[test]
    fn blocked_desktop_retries_ups_before_next_grant() {
        let (mut a, mut v, os, now) = grant();
        assert!(pad(&mut a, &mut v, Trackpad::TapDrag(Phase::Began)));
        os.0.lock().unwrap().blocked = true;
        a.tick(now).unwrap();
        assert_eq!(a.pending_releases(), 1);
        assert!(a.approve_local(scope(1), now).is_err());
        os.0.lock().unwrap().blocked = false;
        a.retry_releases();
        assert_eq!(a.pending_releases(), 0);
        assert_eq!(
            os.0.lock().unwrap().posted.last(),
            Some(&Stroke::Edge(Control::Button(1), false))
        );
    }
    #[test]
    fn partial_chord_fails_closed_and_drop_also_releases() {
        let (mut a, mut v, os, _) = grant();
        os.0.lock().unwrap().fail_at = Some(1);
        assert!(!pad(
            &mut a,
            &mut v,
            Trackpad::SwitchWindow(Direction::Right, Phase::Began)
        ));
        assert_eq!(a.mode(), Mode::Viewing);
        assert_eq!(
            os.0.lock().unwrap().posted.last(),
            Some(&Stroke::Edge(Control::Key(226), false))
        );
        let (mut a, mut v, os, _) = grant();
        assert!(pad(&mut a, &mut v, Trackpad::TapDrag(Phase::Began)));
        drop(a);
        assert_eq!(
            os.0.lock().unwrap().posted.last(),
            Some(&Stroke::Edge(Control::Button(1), false))
        );
    }
    #[test]
    fn viewer_pause_cannot_resurrect_expired_grant() {
        let (mut a, mut v, _, now) = grant();
        let off = v.set_input_enabled(false).unwrap();
        assert!(a.receive(&off, true, now));
        assert_eq!(a.mode(), Mode::Paused);
        let on = v.set_input_enabled(true).unwrap();
        assert!(!a.receive(&on, true, now + TTL));
        assert_eq!(a.mode(), Mode::Viewing);
        assert!(a
            .tick(now + TTL)
            .unwrap()
            .iter()
            .any(|n| n.kind == Kind::Revoke));
    }
    #[test]
    fn unicode_clicks_and_pointer_barrier() {
        let (mut a, mut v, os, now) = grant();
        let button = Control::Button(1);
        let mut p = v
            .batch(&[
                Action::Absolute(0, 1_000_000),
                Action::Change(button, true),
                Action::Relative(128, -64),
                Action::Change(button, false),
                Action::Change(button, true),
                Action::Change(button, false),
                Action::Text("日🎧".into()),
            ])
            .unwrap();
        let m = Movement::from_motion(&p.remove(2), 2).unwrap();
        assert_eq!(m.wire().len(), 25);
        assert!(!a.pointer(m, now));
        for packet in &p[..2] {
            assert!(a.receive(packet, false, now));
        }
        assert!(a.pointer(m, now));
        assert!(!a.pointer(m, now));
        for packet in &p[2..] {
            assert!(a.receive(packet, false, now));
        }
        let log = &os.0.lock().unwrap().posted;
        assert_eq!(log[0], Stroke::Point(-100, 1099));
        assert_eq!(log[2], Stroke::Move(2, -1));
        assert_eq!(log[6..], [Stroke::Scalar('日'), Stroke::Scalar('🎧')]);
    }
    #[test]
    fn native_plan_uses_windows_mapper_and_preserves_precise_scroll() {
        use Trackpad::*;
        let (mut a, mut v, os, _) = grant();
        for g in [
            SecondaryClick,
            MiddleClick,
            ShowAllWindows,
            ShowDesktop,
            NotificationCenter,
            WindowsSearch,
            WindowsSnap(Snap::Left),
            WindowsSnap(Snap::Right),
            WindowsSnap(Snap::Maximize),
            SwitchVirtualDesktop(Direction::Left),
            TrackpadScroll {
                phase: Phase::Began,
                dx_px: 64,
                dy_px: 128,
                natural_scroll: true,
            },
            TrackpadScroll {
                phase: Phase::Ended,
                dx_px: 0,
                dy_px: 0,
                natural_scroll: true,
            },
            TrackpadPinch {
                phase: Phase::Began,
                scale_delta: 120000,
                velocity: 0,
            },
            TrackpadPinch {
                phase: Phase::Ended,
                scale_delta: 0,
                velocity: 0,
            },
        ] {
            assert!(pad(&mut a, &mut v, g));
        }
        assert!(a.ledger.held().is_empty());
        let events = &os.0.lock().unwrap().posted;
        assert!(events.contains(&Stroke::Wheel(-2, 5)));
        let ctrl = Control::Key(224);
        assert!(events.windows(3).any(|w| w
            == [
                Stroke::Edge(ctrl, true),
                Stroke::Wheel(0, 120),
                Stroke::Edge(ctrl, false)
            ]));
        assert!(events.contains(&Stroke::Edge(Control::Button(3), true)));
    }
}
