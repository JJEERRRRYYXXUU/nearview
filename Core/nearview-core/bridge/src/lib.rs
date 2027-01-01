//! Generated clients see typed actions and session events. Apple packet I/O
//! uses the same pinned endpoint and bounded stream framing as the native viewer.
mod direct;
mod mobile;
mod pad;
pub use direct::*;
pub use mobile::*;
use nearview_core::{
    input::{Action, Control, Cutoff},
    pairing::{canonical, Pin},
    session::{Event, Gesture, Options, Viewer},
    transport::{Identity, Review},
    Error,
};
pub use pad::*;
use std::sync::Arc;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ViewerError {
    #[error("Invalid private address or port")]
    Address,
    #[error("Check the fingerprint and pairing approval")]
    Trust,
    #[error("Pairing expired or already used")]
    Expired,
    #[error("A local control grant is required")]
    ViewOnly,
    #[error("Host unavailable")]
    Offline,
    #[error("Unsupported or malformed data")]
    Invalid,
    #[error("Session has ended")]
    Ended,
}
impl From<Error> for ViewerError {
    fn from(err: Error) -> Self {
        match err {
            Error::Endpoint => Self::Address,
            Error::Trust => Self::Trust,
            Error::Expired => Self::Expired,
            Error::ViewOnly => Self::ViewOnly,
            Error::Timeout | Error::Transport => Self::Offline,
            Error::Stopped => Self::Ended,
            _ => Self::Invalid,
        }
    }
}

#[derive(uniffi::Record)]
pub struct Peer {
    pub address: String,
    pub port: u16,
    pub fingerprint: String,
}
#[uniffi::export]
pub fn reviewed_peer(address: String, port: u16, fingerprint: String) -> Result<Peer, ViewerError> {
    if port == 0 {
        return Err(ViewerError::Address);
    }
    Ok(Peer {
        address: canonical(&address)?,
        port,
        fingerprint: fingerprint.parse::<Pin>()?.display(),
    })
}

#[derive(uniffi::Object)]
pub struct Device {
    inner: Arc<Identity>,
}
#[uniffi::export]
impl Device {
    #[uniffi::constructor]
    pub fn generate() -> Result<Arc<Self>, ViewerError> {
        Ok(Arc::new(Self {
            inner: Arc::new(Identity::generate()?),
        }))
    }
    #[uniffi::constructor]
    pub fn restore(mut record: Vec<u8>) -> Result<Arc<Self>, ViewerError> {
        let result = Identity::restore(&record);
        record.fill(0);
        Ok(Arc::new(Self {
            inner: Arc::new(result?),
        }))
    }
    /// Seal immediately using platform protected storage. Never log or export.
    pub fn record_for_keystore(&self) -> Vec<u8> {
        self.inner.record().to_vec()
    }
    pub fn fingerprint(&self) -> String {
        self.inner.pin().display()
    }
    pub fn connect(
        &self,
        peer: Peer,
        hevc: bool,
        audio: bool,
        returning: Option<u64>,
    ) -> Result<Arc<Session>, ViewerError> {
        let options = Options {
            address: peer.address,
            port: peer.port,
            peer: peer.fingerprint.parse()?,
            hevc,
            audio,
            returning,
        };
        Ok(Arc::new(Session {
            inner: Viewer::connect(self.inner.clone(), options)?,
        }))
    }
}

#[derive(uniffi::Record)]
pub struct InvitationPreview {
    pub host_platform: String,
    pub addresses: Vec<String>,
    pub port: u16,
    pub fingerprint: String,
    pub expires: u64,
}
#[derive(uniffi::Object)]
pub struct Enrollment {
    review: Review,
}
#[uniffi::export]
impl Enrollment {
    #[uniffi::constructor]
    pub fn parse(code: String) -> Result<Arc<Self>, ViewerError> {
        Ok(Arc::new(Self {
            review: Review::parse(&code)?,
        }))
    }
    pub fn preview(&self) -> InvitationPreview {
        let offer = self.review.offer();
        InvitationPreview {
            addresses: offer.addresses().to_vec(),
            port: offer.port(),
            fingerprint: offer.host().display(),
            host_platform: offer
                .host_platform
                .unwrap_or(nearview_core::pairing::HostPlatform::Macos)
                .name()
                .to_owned(),
            expires: offer.expires(),
        }
    }
    /// Call on an I/O worker after comparing the Mac fingerprint.
    pub fn enroll(
        &self,
        device: Arc<Device>,
        address: String,
        confirmed: String,
    ) -> Result<Peer, ViewerError> {
        self.enroll_device(device, address, confirmed, String::new())
    }
    pub fn enroll_device(
        &self,
        device: Arc<Device>,
        address: String,
        confirmed: String,
        kind: String,
    ) -> Result<Peer, ViewerError> {
        let fingerprint = self
            .review
            .approve_device(
                &device.inner,
                &address,
                confirmed.parse()?,
                nearview_core::pairing::ViewerKind::named(&kind),
            )?
            .display();
        reviewed_peer(address, self.review.offer().port(), fingerprint)
    }
    pub fn cancel(&self) {
        self.review.cancel();
    }
}

#[derive(uniffi::Enum)]
pub enum EndReason {
    Disconnect,
    Background,
    ScreenLock,
}
#[derive(uniffi::Enum)]
pub enum SessionEvent {
    Quality {
        preset: u8,
        capture_width: u16,
        capture_height: u16,
        width: u16,
        height: u16,
        ceiling: u8,
        detail: u8,
    },
    Displays {
        monitors: Vec<Monitor>,
    },
    Switched {
        monitor: SwitchedMonitor,
    },
    Connected {
        width: u16,
        height: u16,
        sharing: Option<u64>,
        audio: bool,
        wan: bool,
    },
    Resize {
        width: u16,
        height: u16,
    },
    Access {
        epoch: u64,
        held: Vec<u16>,
        paused: bool,
        can_toggle: bool,
    },
    Pipeline {
        datagram: bool,
        queue: u8,
        encode_us: u32,
        stale: u32,
        fps: u16,
        kbps: u32,
        pointer_hz: u16,
    },
    Cursor {
        x: u32,
        y: u32,
        width: u16,
        height: u16,
        through: u32,
    },
    Configure {
        generation: u64,
        hevc: bool,
        width: u16,
        height: u16,
        fps: u8,
        full_range: bool,
        csd0: Vec<u8>,
        csd1: Vec<u8>,
    },
    Video {
        id: u64,
        sync: bool,
        annex_b: Vec<u8>,
    },
    Audio {
        sequence: u64,
        reset: bool,
        opus: Vec<u8>,
    },
    AudioOff,
    Path {
        wan: bool,
        rtt_ms: u32,
        active: Option<PeerPath>,
        hevc: Option<bool>,
        video_kbps: Option<u32>,
        target_kbps: Option<u16>,
    },
    Ended {
        retryable: bool,
        message: String,
    },
}
impl From<Event> for SessionEvent {
    fn from(event: Event) -> Self {
        match event {
            Event::Quality(q) => Self::Quality {
                preset: q.preset as u8,
                capture_width: q.capture.0,
                capture_height: q.capture.1,
                width: q.coded.width,
                height: q.coded.height,
                ceiling: q.ceiling,
                detail: q.detail,
            },
            Event::Displays(list) => Self::Displays {
                monitors: mobile::monitors(list),
            },
            Event::Switched(value) => Self::Switched {
                monitor: value.into(),
            },
            Event::Connected {
                view,
                sharing,
                flags,
                wan,
            } => Self::Connected {
                width: view.width,
                height: view.height,
                sharing,
                wan,
                audio: flags & nearview_core::wire::capability::AUDIO != 0,
            },
            Event::Geometry(view) => Self::Resize {
                width: view.width,
                height: view.height,
            },
            Event::Pipeline(s) => Self::Pipeline {
                datagram: s.datagram,
                queue: s.queue,
                encode_us: s.stage_us,
                stale: s.stale,
                fps: s.fps,
                kbps: s.kbps,
                pointer_hz: s.pointer_hz,
            },
            Event::Cursor(c) => Self::Cursor {
                x: c.x,
                y: c.y,
                width: c.width,
                height: c.height,
                through: c.through,
            },
            Event::Access {
                epoch,
                held,
                paused,
                can_toggle,
            } => Self::Access {
                paused,
                can_toggle,
                epoch,
                held: held
                    .into_iter()
                    .filter_map(|key| match key {
                        Control::Key(usage) => Some(usage),
                        Control::Button(_) => None,
                    })
                    .collect(),
            },
            Event::Config(c) => {
                let (csd0, csd1) = c.codec_data();
                Self::Configure {
                    generation: c.generation,
                    hevc: c.hevc(),
                    width: c.width,
                    height: c.height,
                    fps: c.fps,
                    full_range: c.full_range,
                    csd0,
                    csd1,
                }
            }
            Event::Video(p) => Self::Video {
                id: p.id,
                sync: p.sync,
                annex_b: p.annex_b,
            },
            Event::Audio(p) => Self::Audio {
                sequence: p.sequence,
                reset: p.reset,
                opus: p.opus,
            },
            Event::AudioOff => Self::AudioOff,
            Event::Path {
                wan,
                rtt_ms,
                active,
                hevc,
                video_kbps,
                target_kbps,
            } => Self::Path {
                hevc,
                video_kbps,
                target_kbps,
                wan,
                rtt_ms,
                active: active.map(Into::into),
            },
            Event::Ended(error) => Self::Ended {
                retryable: matches!(error, Error::Timeout | Error::Transport),
                message: error.to_string(),
            },
        }
    }
}

#[derive(uniffi::Object)]
pub struct Session {
    inner: Viewer,
}
#[uniffi::export]
impl Session {
    pub fn poll(&self, timeout_ms: u32) -> Result<Option<SessionEvent>, ViewerError> {
        Ok(self.inner.poll(timeout_ms)?.map(SessionEvent::from))
    }
    pub fn offer_quality(&self, preset: u8) -> Result<(), ViewerError> {
        Ok(self.inner.offer_quality(preset)?)
    }
    pub fn select_quality(&self, preset: u8) -> Result<(), ViewerError> {
        Ok(self.inner.select_quality(preset)?)
    }
    pub fn picture_ready(&self, generation: u64) -> Result<(), ViewerError> {
        Ok(self.inner.picture_ready(generation)?)
    }
    pub fn select_display(&self, display_id: u32) -> Result<(), ViewerError> {
        Ok(self.inner.select_display(display_id)?)
    }
    pub fn set_input_enabled(&self, epoch: u64, enabled: bool) -> Result<(), ViewerError> {
        Ok(self.inner.set_input_enabled(epoch, enabled)?)
    }
    pub fn decoding(&self, us: u32, stale: u32, fps: u16) -> Result<(), ViewerError> {
        Ok(self.inner.decoding(us, stale, fps)?)
    }
    pub fn hardware_key(&self, epoch: u64, usage: u16, down: bool) -> Result<(), ViewerError> {
        let key = Control::Key(usage);
        if !key.valid() {
            return Err(ViewerError::Invalid);
        }
        Ok(self
            .inner
            .input(epoch, Gesture::Actions(vec![Action::Change(key, down)]))?)
    }
    pub fn trackpad_host(&self) -> Option<String> {
        self.inner
            .trackpad_host()
            .map(|platform| platform.name().to_owned())
    }
    pub fn trackpad_input(&self, epoch: u64, payload: Vec<u8>) -> Result<(), ViewerError> {
        self.inner.input(
            epoch,
            Gesture::Trackpad(nearview_core::trackpad::Trackpad::decode(&payload)?),
        )?;
        Ok(())
    }
    pub fn pointer_position(&self, epoch: u64, x: u32, y: u32) -> Result<(), ViewerError> {
        if x > 1_000_000 || y > 1_000_000 {
            return Err(ViewerError::Invalid);
        }
        self.inner
            .input(epoch, Gesture::Actions(vec![Action::Absolute(x, y)]))?;
        Ok(())
    }
    pub fn pointer_button(
        &self,
        epoch: u64,
        secondary: bool,
        down: bool,
    ) -> Result<(), ViewerError> {
        self.hardware_button(epoch, if secondary { 2 } else { 1 }, down)
    }
    pub fn hardware_button(&self, epoch: u64, number: u8, down: bool) -> Result<(), ViewerError> {
        let button = Control::Button(number);
        if !button.valid() {
            return Err(ViewerError::Invalid);
        }
        Ok(self
            .inner
            .input(epoch, Gesture::Actions(vec![Action::Change(button, down)]))?)
    }
    pub fn pointer_click(&self, epoch: u64, secondary: bool) -> Result<(), ViewerError> {
        let button = Control::Button(if secondary { 2 } else { 1 });
        Ok(self.inner.input(
            epoch,
            Gesture::Actions(vec![
                Action::Change(button, true),
                Action::Change(button, false),
            ]),
        )?)
    }
    pub fn pointer_delta(
        &self,
        epoch: u64,
        dx: f64,
        dy: f64,
        scroll: bool,
    ) -> Result<(), ViewerError> {
        if !dx.is_finite() || !dy.is_finite() || dx.abs() > 16384. || dy.abs() > 16384. {
            return Err(ViewerError::Invalid);
        }
        Ok(self.inner.input(epoch, Gesture::Delta(dx, dy, scroll))?)
    }
    pub fn modifier(&self, epoch: u64, usage: u16, down: bool) -> Result<(), ViewerError> {
        if !(224..=227).contains(&usage) {
            return Err(ViewerError::Invalid);
        }
        self.inner.input(
            epoch,
            Gesture::Actions(vec![Action::Change(Control::Key(usage), down)]),
        )?;
        Ok(())
    }
    pub fn tap_key(&self, epoch: u64, usage: u16) -> Result<(), ViewerError> {
        let key = Control::Key(usage);
        if !key.valid() || key.modifier() {
            return Err(ViewerError::Invalid);
        }
        self.inner.input(
            epoch,
            Gesture::Actions(vec![Action::Change(key, true), Action::Change(key, false)]),
        )?;
        Ok(())
    }
    pub fn chord(&self, epoch: u64, modifiers: Vec<u16>, usage: u16) -> Result<(), ViewerError> {
        if !valid_chord(&modifiers, usage) {
            return Err(ViewerError::Invalid);
        }
        let mut keys = modifiers;
        keys.push(usage);
        self.inner.input(epoch, Gesture::Chord(keys))?;
        Ok(())
    }
    pub fn compose(&self, epoch: u64, text: String) -> Result<(), ViewerError> {
        let actions = nearview_core::typing::compose(&text)?;
        self.inner.input(epoch, Gesture::Actions(actions))?;
        Ok(())
    }
    pub fn snippet(&self, epoch: u64, text: String) -> Result<(), ViewerError> {
        if !valid_snippet(&text) {
            return Err(ViewerError::Invalid);
        }
        self.inner
            .input(epoch, Gesture::Actions(vec![Action::Text(text)]))?;
        Ok(())
    }
    pub fn click(&self, epoch: u64, x: u32, y: u32, secondary: bool) -> Result<(), ViewerError> {
        if x > 1_000_000 || y > 1_000_000 {
            return Err(ViewerError::Invalid);
        }
        let key = Control::Button(if secondary { 2 } else { 1 });
        self.inner.input(
            epoch,
            Gesture::Actions(vec![
                Action::Absolute(x, y),
                Action::Change(key, true),
                Action::Change(key, false),
            ]),
        )?;
        Ok(())
    }
    pub fn release_held(&self, epoch: u64) -> Result<(), ViewerError> {
        self.inner.input(epoch, Gesture::ReleaseHeld)?;
        Ok(())
    }
    pub fn video_result(&self, id: u64, accepted: bool, thermal: u8) -> Result<(), ViewerError> {
        self.inner.video_result(id, accepted, thermal)?;
        Ok(())
    }
    pub fn audio_result(
        &self,
        accepted: bool,
        depth_ms: u8,
        decoded: u32,
    ) -> Result<(), ViewerError> {
        self.inner.audio_result(accepted, depth_ms, decoded)?;
        Ok(())
    }
    pub fn disable_audio(&self) -> Result<(), ViewerError> {
        Ok(self.inner.disable_audio()?)
    }
    pub fn stop(&self, reason: EndReason) {
        self.inner.stop(match reason {
            EndReason::Disconnect => Cutoff::Disconnect,
            EndReason::Background => Cutoff::Background,
            EndReason::ScreenLock => Cutoff::ScreenLock,
        });
    }
}
fn valid_chord(modifiers: &[u16], usage: u16) -> bool {
    modifiers.len() <= 4
        && usage < 224
        && Control::Key(usage).valid()
        && modifiers
            .iter()
            .enumerate()
            .all(|(i, key)| (224..=227).contains(key) && !modifiers[..i].contains(key))
}
fn valid_snippet(text: &str) -> bool {
    (1..=512).contains(&text.len())
        && !text
            .chars()
            .any(|c| c.is_control() || c == '\u{2028}' || c == '\u{2029}')
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn secret_record_only_roundtrips_a_whole_identity() {
        let first = Device::generate().unwrap();
        let loaded = Device::restore(first.record_for_keystore()).unwrap();
        assert_eq!(first.fingerprint(), loaded.fingerprint());
        assert!(Device::restore(vec![0; 15]).is_err());
    }
    #[test]
    fn address_and_shortcut_validation_at_native_boundary() {
        let fp = Pin::certificate(b"fixture").display();
        assert!(reviewed_peer("127.0.0.1".into(), 49514, fp.clone()).is_err());
        assert!(reviewed_peer("viewer.local".into(), 0, fp.clone()).is_err());
        assert_eq!(
            reviewed_peer("Viewer.Local".into(), 49514, fp)
                .unwrap()
                .address,
            "viewer.local"
        );
        assert!(valid_snippet("a 🦀"));
        for bad in ["x\n", "\u{2028}", "", &"x".repeat(513)] {
            assert!(!valid_snippet(bad));
        }
        assert!(valid_chord(&[224, 225], 6));
        assert!(!valid_chord(&[224, 224], 6));
        assert!(!valid_chord(&[232], 5));
        assert!(!valid_chord(&[], 57));
    }
}
