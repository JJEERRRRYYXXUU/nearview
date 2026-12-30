//! A Darwin-only, offline integration test. Swift links the actual production
//! modules, hardware encoder, Network.framework TLS and mock-only input adapter.
use super::*;
use crate::{
    pairing::{unix_time, Invitation},
    transport::enroll_route,
};
use std::{
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, Command as Process, Stdio},
    sync::OnceLock,
};

static BUILD: OnceLock<PathBuf> = OnceLock::new();
static HARDWARE: Mutex<()> = Mutex::new(());

struct Peer {
    child: Child,
    lines: sync::Receiver<String>,
    pin: Pin,
    port: u16,
}

impl Drop for Peer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
impl Peer {
    fn start(mode: &str, id: &Identity) -> Self {
        let exe = BUILD.get_or_init(|| {
            let root = Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../..")
                .canonicalize()
                .unwrap();
            let status = Process::new("python3")
                .current_dir(&root)
                .args(["-B", "Scripts/build-local.py", "CorePeer"])
                .status()
                .unwrap();
            assert!(status.success(), "Swift test peer did not compile");
            root.join(".build/core-peer/CorePeer")
        });
        let mut child = Process::new(exe)
            .arg(mode)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let reader = BufReader::new(child.stdout.take().unwrap());
        let (tx, lines) = sync::sync_channel(8);
        std::thread::spawn(move || {
            for line in reader.lines().map_while(std::result::Result::ok) {
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        let mut peer = Self {
            child,
            lines,
            pin: id.pin(),
            port: 0,
        };
        peer.pin = peer.line().parse().expect("no Swift pin");
        peer.send(&id.pin().display());
        peer.port = peer.line().parse().expect("Swift did not bind");
        peer
    }
    fn line(&self) -> String {
        self.lines
            .recv_timeout(Duration::from_secs(10))
            .expect("Swift peer unavailable")
    }
    fn send(&mut self, s: &str) {
        writeln!(self.child.stdin.as_mut().unwrap(), "{s}").unwrap();
    }
    fn expect(&self, s: &str) {
        assert!(
            self.line() == s,
            "unexpected Swift peer response, expected {s}"
        );
    }
    fn finish(mut self) {
        self.expect("confirmed");
        assert!(self.child.wait().unwrap().success());
    }
    fn viewer(&self, id: Arc<Identity>, wan: bool, returning: Option<u64>) -> Viewer {
        Viewer::launch(
            id,
            Options {
                address: "test.local".into(),
                port: self.port,
                peer: self.pin,
                hevc: true,
                audio: true,
                returning,
            },
            Some(Route::loopback(self.port, wan)),
        )
        .unwrap()
    }
}

#[test]
fn approved_swift_enrollment() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let id = Identity::generate().unwrap();
    let mut peer = Peer::start("pair", &id);
    let offer = Invitation::parse(&peer.line(), unix_time().unwrap()).unwrap();
    assert_eq!(offer.host(), peer.pin);
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        timeout(
            Duration::from_secs(8),
            enroll_route(&id, &offer, Route::loopback(peer.port, false)),
        )
        .await
        .unwrap()
        .unwrap();
    });
    peer.send("enrolled");
    peer.finish();
}

#[test]
fn untrusted_swift_leaf_never_receives_hello() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let id = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start("wrong-pin", &id);
    peer.pin = Pin::certificate(b"not the server");
    let viewer = peer.viewer(id, false, None);
    assert!(matches!(
        viewer.poll(1000),
        Ok(Some(Event::Ended(Error::Trust)))
    ));
    peer.send("finish");
    peer.finish();
}

#[derive(Default)]
struct Playback {
    frames: usize,
    audio: usize,
    clock: bool,
    codec: Option<bool>,
    sharing: Option<u64>,
    flags: u16,
    epoch: u64,
    held: Vec<Control>,
    last_frame: u64,
    paused: bool,
    toggle: bool,
}
impl Playback {
    fn until(&mut self, viewer: &Viewer, done: impl Fn(&Self) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(12);
        while !done(self) {
            assert!(
                Instant::now() < deadline,
                "timeout after {} pictures, {} audio packets",
                self.frames,
                self.audio
            );
            match viewer.poll(250).unwrap() {
                Some(Event::Connected {
                    view,
                    sharing,
                    flags,
                    ..
                }) => {
                    assert_eq!((view.width, view.height), (960, 540));
                    assert_eq!(flags & (cap::CLIPBOARD | cap::METRICS), 0);
                    self.sharing = sharing;
                    self.flags = flags;
                }
                Some(Event::Access {
                    epoch,
                    held,
                    paused,
                    can_toggle,
                }) => {
                    self.paused = paused;
                    self.toggle = can_toggle;
                    self.epoch = epoch;
                    self.held = held;
                }
                Some(Event::Config(config)) => {
                    let (first, second) = config.codec_data();
                    assert!(first.starts_with(&[0, 0, 0, 1]));
                    assert_eq!(second.is_empty(), config.hevc());
                    self.codec = Some(config.hevc());
                }
                Some(Event::Video(p)) => {
                    assert!(p.id > self.last_frame && p.annex_b.starts_with(&[0, 0, 0, 1]));
                    assert!(self.frames > 0 || p.sync);
                    self.last_frame = p.id;
                    self.frames += 1;
                    // The test sink checks real coded data and ACK semantics.
                    // Android's native decoder is not exercised by this test.
                    viewer.video_result(p.id, true, 0).unwrap();
                }
                Some(Event::Audio(p)) => {
                    assert!(!p.opus.is_empty());
                    self.audio += 1;
                    viewer.audio_result(true, 0, 0).unwrap();
                }
                Some(Event::Path { .. } | Event::Pipeline(_) | Event::Cursor(_)) => {
                    self.clock = true
                }
                Some(Event::Ended(why)) => {
                    panic!("session failed after {} pictures: {why}", self.frames)
                }
                Some(
                    Event::Quality(_)
                    | Event::Geometry(_)
                    | Event::AudioOff
                    | Event::Displays(_)
                    | Event::Switched(_),
                ) => panic!("unexpected media change"),
                None => {}
            }
        }
    }
}

#[test]
fn swift_display_switch_keeps_video_audio_and_view_only() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let identity = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start("displays", &identity);
    let viewer = peer.viewer(identity, false, None);
    let required = cap::AUDIO | cap::FEEDBACK | cap::SESSION | cap::MULTI_DISPLAY_V1;
    viewer.offer_quality(1).unwrap();
    assert!(viewer.select_quality(4).is_err());
    let mut quality = None;
    let mut audio = 0;
    let mut active = 0;
    let mut switched = 0;
    let mut generation = 0;
    let mut width = 0;
    let mut last = 0;
    for (target, expected_width) in [(1, 960), (2, 1024), (1, 960)] {
        if generation != 0 {
            viewer.select_display(target).unwrap();
        }
        let deadline = Instant::now() + Duration::from_secs(8);
        let prior = generation;
        let blocks = audio;
        let mut pictured = false;
        while !pictured
            || active != target
            || audio < blocks + 5
            || (prior != 0 && switched != target)
        {
            assert!(Instant::now() < deadline, "no live media after selection");
            match viewer.poll(200).unwrap() {
                Some(Event::Connected { view, flags, .. }) => {
                    assert_eq!(generation, 0);
                    assert_eq!(flags & required, required);
                    generation = view.generation;
                }
                Some(Event::Quality(status)) => {
                    assert_eq!(status.preset, crate::quality::Preset::SharpText);
                    quality = Some(status.coded);
                }
                Some(Event::Displays(list)) => {
                    assert_eq!(list.0.len(), 2);
                    active = list.0.iter().find(|d| d.active).unwrap().id;
                }
                Some(Event::Switched(d)) => {
                    assert_eq!((d.id, d.width), (target, expected_width));
                    switched = d.id;
                }
                Some(Event::Geometry(view)) => {
                    assert_ne!(view.generation, prior);
                    assert_eq!(view.width, expected_width);
                    generation = view.generation;
                    width = 0;
                }
                Some(Event::Config(config)) => width = config.width,
                Some(Event::Video(p)) => {
                    assert!(p.id > last);
                    last = p.id;
                    if !pictured && generation != prior {
                        assert_eq!(width, expected_width);
                        assert!(p.sync);
                        assert_eq!(quality.unwrap().generation, generation);
                        viewer.picture_ready(generation).unwrap();
                        pictured = true;
                    }
                    viewer.video_result(p.id, true, 0).unwrap();
                }
                Some(Event::Audio(_)) => {
                    audio += 1;
                    viewer.audio_result(true, 0, 0).unwrap();
                }
                Some(Event::Access { epoch, held, .. }) => assert!(epoch == 0 && held.is_empty()),
                Some(Event::Path { .. } | Event::Pipeline(_) | Event::Cursor(_)) | None => (),
                Some(Event::Ended(_) | Event::AudioOff) => panic!("media interrupted"),
            }
        }
        if target == 2 {
            peer.send(&prior.to_string());
            peer.expect("delayed");
        }
    }
    peer.send("switched");
    peer.finish();
}

#[test]
fn swift_legacy_h264() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let identity = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start("legacy", &identity);
    let viewer = peer.viewer(identity, false, None);
    let mut state = Playback::default();
    state.until(&viewer, |s| s.frames >= 60 && s.clock);
    assert_eq!(state.codec, Some(false));
    assert_eq!(state.flags & !cap::LEGACY, 0);
    assert_eq!(state.sharing, None);
    assert_eq!(state.audio, 0);
    peer.send("finish");
    peer.finish();
}

#[test]
fn swift_one_approval_five_local_pauses_and_host_revocation() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let id = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start("pause", &id);
    let viewer = peer.viewer(id, false, None);
    let mut state = Playback::default();
    state.until(&viewer, |s| s.frames >= 20 && s.audio >= 8 && s.clock);
    assert_eq!(viewer.set_input_enabled(1, true), Err(Error::ViewOnly));
    peer.send("approve");
    state.until(&viewer, |s| s.epoch != 0 && s.toggle);
    for _ in 0..5 {
        let epoch = state.epoch;
        viewer
            .input(
                epoch,
                Gesture::Actions(vec![
                    Action::Change(Control::Key(224), true),
                    Action::Change(Control::Button(1), true),
                ]),
            )
            .unwrap();
        state.until(&viewer, |s| s.held.len() == 2);
        peer.send("holding");
        peer.expect("held");
        viewer.set_input_enabled(epoch, false).unwrap();
        state.until(&viewer, |s| s.paused && s.held.is_empty());
        assert_eq!(
            viewer.input(state.epoch, Gesture::ReleaseHeld),
            Err(Error::ViewOnly)
        );
        assert_eq!(viewer.set_input_enabled(epoch, true), Err(Error::ViewOnly));
        peer.send("paused");
        peer.expect("empty");
        viewer.set_input_enabled(state.epoch, true).unwrap();
        state.until(&viewer, |s| !s.paused && s.epoch != 0);
    }
    let prior = state.epoch;
    peer.send("revoke");
    state.until(&viewer, |s| s.epoch == 0);
    assert_eq!(viewer.set_input_enabled(prior, true), Err(Error::ViewOnly));
    peer.send("finish");
    peer.finish();
}

fn session_test(hevc: bool) {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let identity = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start(if hevc { "hevc" } else { "h264" }, &identity);
    let mut viewer = peer.viewer(identity.clone(), hevc, None);
    let mut state = Playback::default();
    state.until(&viewer, |s| s.frames >= 20 && s.audio >= 8 && s.clock);
    assert_eq!(state.codec, Some(hevc));
    let required = cap::AUDIO | cap::FEEDBACK | cap::SESSION | cap::PATH_STATS | cap::INPUT;
    assert_eq!(state.flags & required, required);
    assert_eq!(state.flags & cap::VIA_OVERLAY != 0, hevc);
    assert!(state.sharing.is_some());
    assert_eq!(state.epoch, 0);
    assert_eq!(
        viewer.input(1, Gesture::Chord(vec![224, 6])),
        Err(Error::ViewOnly)
    );
    peer.send("approve");
    state.until(&viewer, |s| s.epoch != 0);
    let epoch = state.epoch;
    viewer.input(epoch, Gesture::Chord(vec![224, 6])).unwrap();
    // The native stream-only transport exercises coalesced motion fallback
    // as a standalone pointer gesture before the reliable button pair.
    viewer
        .input(
            epoch,
            Gesture::Actions(vec![Action::Absolute(250_000, 500_000)]),
        )
        .unwrap();
    viewer
        .input(
            epoch,
            Gesture::Actions(vec![
                Action::Change(Control::Button(1), true),
                Action::Change(Control::Button(1), false),
                Action::Change(Control::Key(225), true),
                Action::Change(Control::Key(4), true),
            ]),
        )
        .unwrap();
    let granted = Instant::now();
    // Survive an entire lease period. Only valid host challenges extend it.
    state.until(&viewer, |s| {
        s.held.len() == 2 && s.frames >= 60 && granted.elapsed() > Duration::from_millis(1300)
    });
    peer.send("check");
    peer.expect("held");
    if !hevc {
        viewer.stop(Cutoff::Background);
        assert_eq!(
            viewer.input(epoch, Gesture::ReleaseHeld),
            Err(Error::ViewOnly)
        );
        peer.send("background");
        peer.expect("cleared");
        viewer = peer.viewer(identity, false, state.sharing);
        let mut next = Playback::default();
        next.until(&viewer, |s| s.frames >= 4 && s.audio >= 2);
        assert_eq!(next.sharing, state.sharing);
        assert!(next.held.is_empty() && next.epoch == 0);
        assert_eq!(
            viewer.input(epoch, Gesture::ReleaseHeld),
            Err(Error::ViewOnly)
        );
        peer.send("return");
    }
    peer.send("stop");
    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        assert!(Instant::now() < deadline);
        match viewer.poll(250) {
            Ok(Some(Event::Ended(why))) => {
                assert_eq!(why, Error::Stopped);
                break;
            }
            Ok(Some(Event::Video(p))) => {
                let _ = viewer.video_result(p.id, true, 0);
            }
            Ok(Some(Event::Audio(_))) => {
                let _ = viewer.audio_result(true, 0, 0);
            }
            Err(e) => panic!("missing host stop: {e}"),
            _ => {}
        }
    }
    peer.finish();
}
#[test]
fn swift_attended_h264_and_return() {
    session_test(false);
}
#[test]
fn swift_attended_hevc_over_overlay_policy() {
    session_test(true);
}

#[test]
fn unpaired_client_certificate_never_starts_capture() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let expected = Identity::generate().unwrap();
    let mut peer = Peer::start("wrong-client", &expected);
    let viewer = peer.viewer(Arc::new(Identity::generate().unwrap()), false, None);
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        assert!(Instant::now() < deadline);
        match viewer.poll(250) {
            Ok(None) => continue,
            Ok(Some(Event::Ended(_))) => break,
            _ => panic!("a different client leaf must not be admitted"),
        }
    }
    peer.send("finish");
    peer.finish();
}

#[test]
fn a_replaced_share_never_starts_media_or_returns_control() {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let id = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start("stale-share", &id);
    let generation = peer.line().parse::<u64>().unwrap();
    let old = generation.checked_add(1).unwrap_or(1);
    let viewer = peer.viewer(id, false, Some(old));
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        assert!(Instant::now() < deadline);
        match viewer.poll(250) {
            Ok(None) => continue,
            Ok(Some(Event::Ended(Error::Stopped))) => break,
            _ => panic!("a changed sharing generation must be terminal"),
        }
    }
    assert_eq!(viewer.input(1, Gesture::ReleaseHeld), Err(Error::ViewOnly));
    peer.send("rejected");
    peer.finish();
}

fn revoke_regrant_fixture(mode: &str, cutoff: Cutoff) {
    let _serial = HARDWARE.lock().unwrap_or_else(|p| p.into_inner());
    let id = Arc::new(Identity::generate().unwrap());
    let mut peer = Peer::start(mode, &id);
    let viewer = peer.viewer(id, false, None);
    let mut state = Playback::default();
    state.until(&viewer, |s| s.frames >= 20 && s.audio >= 8 && s.clock);
    assert_eq!(state.epoch, 0);
    peer.send("approve");
    state.until(&viewer, |s| s.epoch != 0);
    let old = state.epoch;
    let hold = || {
        Gesture::Actions(vec![
            Action::Change(Control::Key(224), true),
            Action::Change(Control::Button(1), true),
        ])
    };
    viewer.input(old, hold()).unwrap();
    state.until(&viewer, |s| s.held.len() == 2);
    peer.send("first-hold");
    state.until(&viewer, |s| s.epoch == 0);
    assert!(state.held.is_empty());
    assert_eq!(viewer.input(old, hold()), Err(Error::ViewOnly));
    peer.send("approve-again");
    state.until(&viewer, |s| s.epoch != 0);
    assert_ne!(state.epoch, old);
    assert_eq!(viewer.input(old, hold()), Err(Error::ViewOnly));
    viewer.input(state.epoch, hold()).unwrap();
    state.until(&viewer, |s| s.held.len() == 2);
    peer.send("second-hold");
    peer.expect("held");
    viewer.stop(cutoff);
    assert_eq!(viewer.input(state.epoch, hold()), Err(Error::ViewOnly));
    peer.send("closed");
    peer.finish();
}

#[test]
fn swift_revocation_regrant_then_screen_lock_clears_keys_and_buttons() {
    revoke_regrant_fixture("lock", Cutoff::ScreenLock);
}

#[test]
fn swift_revocation_regrant_then_disconnect_clears_keys_and_buttons() {
    revoke_regrant_fixture("disconnect", Cutoff::Disconnect);
}
