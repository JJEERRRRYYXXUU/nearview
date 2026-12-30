//! Owner approval lives in one armed host. A transport grant, input
//! sequence, geometry and held actions always live on the shorter connection.
//! There is deliberately no wire representation or persistence for this type.
use crate::pairing::Pin;

#[derive(Default)]
pub struct InteractiveLease {
    scope: Option<(u64, Pin)>,
    ended: bool,
    paused: bool,
}

impl InteractiveLease {
    /// Called by the attended host only after local approval.
    pub fn remember(&mut self, generation: u64, peer: Pin) -> bool {
        if generation == 0 || self.ended {
            return false;
        }
        self.scope = Some((generation, peer));
        self.paused = false;
        true
    }

    /// Only the authenticated channel's pin is eligible. A changed binding
    /// invalidates the previous approval even if the original viewer returns.
    pub fn permits(&mut self, generation: u64, authenticated: Pin) -> bool {
        if self.scope != Some((generation, authenticated)) {
            self.forget();
        }
        self.scope.is_some()
    }
    /// Local mode belongs to an existing lease. It cannot create or extend one.
    pub fn set_paused(&mut self, generation: u64, peer: Pin, paused: bool) -> bool {
        if !self.permits(generation, peer) {
            return false;
        }
        self.paused = paused;
        true
    }
    pub fn paused(&self) -> bool {
        self.paused
    }
    pub fn forget(&mut self) {
        self.paused = false;
        self.scope = None;
    }
    pub fn finish(&mut self) {
        self.ended = true;
        self.forget();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        input::{Action, Control, Cutoff, Sender},
        wire::{Kind, Packet},
    };
    #[test]
    fn five_returns_and_display_changes_never_reuse_held_input() {
        let viewer = Pin::certificate(b"viewer");
        let mut lease = InteractiveLease::default();
        assert!(!lease.permits(11, viewer));
        assert!(lease.remember(11, viewer));
        let held = [Control::Key(227), Control::Key(4), Control::Button(1)];
        for session in 1..=6 {
            let mut sender = Sender::new(session, 1).unwrap();
            for geometry in [1u64, 2] {
                assert!(!sender.interactive() && sender.held().is_empty());
                assert!(lease.permits(11, viewer));
                let grant = 2 * session + geometry;
                let body = [grant.to_be_bytes(), geometry.to_be_bytes()].concat();
                sender
                    .receive(&Packet::new(Kind::Grant, session, 1, body).unwrap())
                    .unwrap();
                assert!(sender.interactive());
                sender
                    .batch(&held.map(|c| Action::Change(c, true)))
                    .unwrap();
                let released = if geometry == 1 {
                    sender.change_geometry(2).unwrap()
                } else {
                    sender.cutoff(Cutoff::Background)
                };
                assert_eq!(released, [held[2], held[1], held[0]]);
                assert!(sender.held().is_empty() && !sender.interactive());
            }
        }
    }
    #[test]
    fn changed_pin_generation_and_owner_revocation_fail_closed() {
        let mut lease = InteractiveLease::default();
        let a = Pin::certificate(b"first");
        let b = Pin::certificate(b"second");
        assert!(!lease.remember(0, a));
        assert!(lease.remember(1, a));
        assert!(!lease.permits(1, b));
        assert!(!lease.permits(1, a));
        assert!(lease.remember(1, a));
        assert!(!lease.permits(2, a));
        assert!(lease.remember(2, a));
        lease.forget();
        assert!(!lease.permits(2, a));
        assert!(lease.remember(2, a));
        lease.finish();
        assert!(!lease.remember(2, a));
        assert!(!lease.permits(2, a));
    }
}
