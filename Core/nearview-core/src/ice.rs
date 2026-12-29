//! Proposed direct_p2p_ice_v1. This module is deliberately pure: no STUN
//! service, socket, DNS request, signaling service or production route.
//! An authenticated, attended controller would supply the events below.
use crate::{
    wire::{
        capability::{DIRECT_P2P_ICE_V1, REQUIRED, SESSION},
        Revision,
    },
    Error, Result,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum State {
    Disabled,
    Gathering,
    Checking,
    Nominated,
    Connected,
    Failed,
    Stopped,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Event {
    /// An authenticated, expiring exchange bound both candidates to this share.
    Candidates {
        local: u64,
        remote: u64,
    },
    /// A future STUN agent has validated both directions and nominated the pair.
    VerifiedChecks {
        local: u64,
        remote: u64,
    },
    /// A fresh, pinned QUIC handshake has echoed the original sharing generation.
    PinnedHandshake,
    /// Local serial for a fresh, authenticated consent response on the
    /// nominated pair. A late or repeated response cannot extend the lease.
    Consent {
        check: u64,
    },
    Tick,
    NetworkChange,
    Stop,
}

#[derive(Debug)]
pub struct IcePlan {
    state: State,
    sharing: u64,
    pair: Option<(u64, u64)>,
    last: u64,
    deadline: u64,
    last_consent: u64,
}
impl Default for IcePlan {
    fn default() -> Self {
        Self {
            state: State::Disabled,
            sharing: 0,
            pair: None,
            last: 0,
            deadline: 0,
            last_consent: 0,
        }
    }
}
impl IcePlan {
    pub fn state(&self) -> State {
        self.state
    }
    pub fn start(
        &mut self,
        revision: Revision,
        flags: u16,
        attended_opt_in: bool,
        sharing: u64,
        now: u64,
    ) -> Result<()> {
        let required = REQUIRED | SESSION | DIRECT_P2P_ICE_V1;
        if self.state != State::Disabled
            || revision != Revision::V3
            || flags & required != required
            || !attended_opt_in
            || sharing == 0
        {
            return Err(Error::State);
        }
        self.state = State::Gathering;
        self.sharing = sharing;
        self.last = now;
        self.deadline = now.saturating_add(5_000_000_000);
        Ok(())
    }
    fn end(&mut self, state: State) {
        self.pair = None;
        self.sharing = 0;
        self.deadline = 0;
        self.last_consent = 0;
        self.state = state;
    }
    pub fn advance(&mut self, sharing: u64, event: Event, now: u64) -> Result<State> {
        if event == Event::Stop {
            self.end(State::Stopped);
            return Ok(self.state);
        }
        if matches!(self.state, State::Disabled | State::Stopped | State::Failed) {
            return Err(Error::State);
        }
        if sharing != self.sharing || now < self.last || event == Event::NetworkChange {
            self.end(State::Failed);
            return Err(Error::State);
        }
        if now >= self.deadline {
            self.end(State::Failed);
            return Err(Error::Timeout);
        }
        self.last = now;
        match (self.state, event) {
            (_, Event::Tick) => {}
            (State::Gathering, Event::Candidates { local, remote })
                if local != 0 && remote != 0 =>
            {
                self.pair = Some((local, remote));
                self.state = State::Checking;
                self.deadline = now.saturating_add(8_000_000_000);
            }
            (State::Checking, Event::VerifiedChecks { local, remote })
                if self.pair == Some((local, remote)) =>
            {
                self.state = State::Nominated;
                self.deadline = now.saturating_add(6_000_000_000);
            }
            (State::Connected, Event::Consent { check }) if check > self.last_consent => {
                self.last_consent = check;
                self.deadline = now.saturating_add(15_000_000_000);
            }
            (State::Nominated, Event::PinnedHandshake) => {
                self.state = State::Connected;
                self.deadline = now.saturating_add(15_000_000_000);
            }
            _ => {
                self.end(State::Failed);
                return Err(Error::State);
            }
        }
        Ok(self.state)
    }
}
