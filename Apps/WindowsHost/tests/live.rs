//! Real UDP, pinned iroh sessions, shared production viewer and Windows
//! controller. Only the display/encoder and OS input sink are test doubles.
use nearview_core::{
    input::{Control, Cutoff},
    p2p::{Destination, Invite, Key, Node, Policy, Role},
    pairing::{unix_time, HostPlatform, ViewerKind},
    session::{Event, Gesture, Options, Viewer},
    trackpad::{Direction, Phase, Trackpad},
    Result,
};
use nearview_host_windows::{
    control::{Authority, Mode, Sink, Stroke},
    packets::{Format, Frame, Packetizer},
    route::{windows_ticket, Network},
    screen::{Bounds, Monitor, Rotation},
    stream::{run, Link, Listen, Platform, Preview, Progress, Source, Video},
};
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};
use tokio::sync::watch;

#[derive(Clone, Default)]
struct Machine {
    events: Arc<Mutex<Vec<Stroke>>>,
    frames: Arc<AtomicUsize>,
    audio: Arc<AtomicUsize>,
}
struct TestAudio(Arc<AtomicUsize>);
impl Listen for TestAudio {
    fn read(&mut self, pcm: &mut Vec<i16>) -> Result<bool> {
        std::thread::sleep(Duration::from_millis(10));
        pcm.clear();
        pcm.extend((0..960).map(|i| if i % 120 < 60 { 2500 } else { -2500 }));
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(true)
    }
}
impl Drop for TestAudio {
    fn drop(&mut self) {
        self.0.store(usize::MAX, Ordering::SeqCst);
    }
}
impl Sink for Machine {
    fn permitted(&self) -> bool {
        true
    }
    fn post(&mut self, _: Bounds, s: Stroke) -> bool {
        self.events.lock().unwrap().push(s);
        true
    }
}
struct Producer {
    mux: Packetizer,
    calls: Arc<AtomicUsize>,
}
impl Video for Producer {
    fn next(&mut self, key: bool, _rate: u32) -> Result<Option<Frame>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        let data = if key {
            &[
                0, 0, 1, 103, 100, 0, 51, 0, 0, 1, 104, 1, 2, 0, 0, 1, 101, 88,
            ][..]
        } else {
            &[0, 0, 1, 65, 88]
        };
        self.mux.picture(data, false)
    }
}
impl Platform for Machine {
    fn available(&self) -> bool {
        true
    }
    fn monitors(&self) -> Result<Vec<Monitor>> {
        let m = Monitor {
            id: 1,
            adapter: 0,
            output: 0,
            dpi: 192,
            rotation: Rotation::Normal,
            primary: true,
            bounds: Bounds::edges(0, 0, 3456, 2234)?,
        };
        let n = Monitor {
            id: 2,
            adapter: 0,
            output: 1,
            dpi: 96,
            rotation: Rotation::Normal,
            primary: false,
            bounds: Bounds::edges(-1280, 0, 0, 720)?,
        };
        Ok(vec![m, n])
    }
    fn preview(&self, _: &Monitor) -> Result<Preview> {
        Ok((16, 9, vec![0; 16 * 9 * 4]))
    }
    fn audio(&self) -> Result<Box<dyn Listen>> {
        Ok(Box::new(TestAudio(self.audio.clone())))
    }
    fn video(&self, _: &Monitor, f: Format) -> Result<Box<dyn Video>> {
        Ok(Box::new(Producer {
            mux: Packetizer::new(f),
            calls: self.frames.clone(),
        }))
    }
}

async fn direct(key: &Key, role: Role) -> Arc<Node> {
    Node::bind(key, Policy::DirectOnly, role, 0).await.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn windows_uri_single_use_confirmation_and_credential_free_saved_target() {
    tokio::time::timeout(Duration::from_secs(25), async {
        let host = Key::generate();
        let phone = Key::generate();
        let invitation = direct(&host, Role::Enrollment).await;
        let client = direct(&phone, Role::Viewer).await;
        let (code, expires) = windows_ticket(&invitation).await.unwrap();
        assert!(expires > unix_time().unwrap() && expires <= unix_time().unwrap() + 120);
        let t = Invite::parse(&code).unwrap();
        assert_eq!(t.host_platform, Some(HostPlatform::Windows));
        assert!(Invite::parse_at(&code, expires).is_err());
        let ((), answer) = tokio::join!(
            async {
                let request = invitation.request().await.unwrap();
                assert_eq!(request.peer().id(), phone.id());
                assert_eq!(request.viewer_kind().name(), "android_tablet");
                assert!(!request.peer().has_lan());
                request.approve().await.unwrap();
            },
            client.enroll_device(&t, host.fingerprint(), ViewerKind::named("android_tablet"))
        );
        let saved = answer.unwrap().saved();
        assert_eq!(Destination::restore(&saved).unwrap().id(), host.id());
        assert!(Invite::parse(&saved).is_err());
        assert!(invitation.request().await.is_err());
        tokio::join!(client.shutdown(), invitation.shutdown());
    })
    .await
    .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn live_viewer_acks_fence_display_changes_pointer_gestures_and_disconnect() {
    let host = Key::generate();
    let phone = Key::generate();
    let listener = direct(&host, Role::Host(Destination::pin_only(phone.id()))).await;
    let address = listener.destination().await.unwrap();
    let client = direct(&phone, Role::Viewer).await;
    let m = Machine::default();
    let platform = Arc::new(m.clone());
    let control = Arc::new(Mutex::new(Authority::new(m.clone())));
    let (progress, rx) = watch::channel(Progress::default());
    let (_select, select) = watch::channel(1);
    let task = {
        let server = listener.clone();
        let input = control.clone();
        tokio::spawn(async move {
            let io = server.accept().await.unwrap();
            let source = Source {
                monitors: platform.monitors().unwrap(),
                platform,
                selected: 1,
                audio: false,
                switch: true,
            };
            run(Link {
                generation: 55,
                source,
                progress,
                input,
                io,
                select,
            })
            .await
        })
    };
    let permit = control.clone();
    let os = m.clone();
    let viewer = Viewer::connect_direct(
        client.clone(),
        Options {
            address: address.saved(),
            peer: host.fingerprint(),
            port: 0,
            hevc: false,
            audio: false,
            returning: None,
        },
    )
    .unwrap();
    tokio::task::spawn_blocking(move || {
        let start = Instant::now();
        let mut epoch = 0;
        let mut geometry = 0;
        let mut sharp = false;
        let mut first = true;
        let mut switched = false;
        let mut second = false;
        let mut approved = false;
        let mut gestures = false;
        let mut checked = false;
        while start.elapsed() < Duration::from_secs(20) {
            if let Some(event) = viewer.poll(25).unwrap() {
                match event {
                    Event::Connected { sharing, .. } => {
                        assert_eq!(sharing, Some(55));
                        viewer.offer_quality(1).unwrap();
                    }
                    Event::Geometry(g) => {
                        geometry = g.generation;
                        if (g.width, g.height) == (2476, 1600) {
                            sharp = true;
                        }
                        if (g.width, g.height) == (1280, 720) {
                            second = true;
                        }
                    }
                    Event::Video(p) => {
                        if sharp && first {
                            first = false;
                            assert!(p.sync);
                            std::thread::sleep(Duration::from_millis(160));
                            let before = os.frames.load(Ordering::SeqCst);
                            std::thread::sleep(Duration::from_millis(140));
                            assert_eq!(
                                before,
                                os.frames.load(Ordering::SeqCst),
                                "no encode credit without an ACK"
                            );
                            checked = true;
                        }
                        viewer.video_result(p.id, true, 0).unwrap();
                        if geometry != 0 {
                            viewer.picture_ready(geometry).unwrap();
                        }
                    }
                    Event::Access { epoch: id, .. } => epoch = id,
                    Event::Ended(e) => panic!("unexpected transport close {e:?}"),
                    _ => {}
                }
            }
            if let Some(scope) = rx.borrow().ready {
                if sharp && !approved && viewer.trackpad_host() == Some(HostPlatform::Windows) {
                    let mut auth = permit.lock().unwrap();
                    assert_eq!(auth.mode(), Mode::Viewing);
                    auth.approve_local(scope, Instant::now()).unwrap();
                    approved = true;
                }
                if second && scope.geometry == geometry {
                    assert_eq!(permit.lock().unwrap().mode(), Mode::Viewing);
                    assert!(os
                        .events
                        .lock()
                        .unwrap()
                        .contains(&Stroke::Edge(Control::Key(226), false)));
                    break;
                }
            }
            if epoch != 0 && !gestures {
                viewer.input(epoch, Gesture::Delta(8., 0., false)).unwrap();
                viewer
                    .input(
                        epoch,
                        Gesture::Trackpad(Trackpad::SwitchWindow(Direction::Right, Phase::Began)),
                    )
                    .unwrap();
                gestures = true;
            }
            if !switched
                && os
                    .events
                    .lock()
                    .unwrap()
                    .contains(&Stroke::Edge(Control::Key(226), true))
            {
                assert!(os.events.lock().unwrap().contains(&Stroke::Move(16, 0)));
                viewer.select_display(2).unwrap();
                switched = true;
            }
        }
        assert!(sharp && switched && second && checked);
        assert!(start.elapsed() < Duration::from_secs(20));
        viewer.stop(Cutoff::Disconnect);
    })
    .await
    .unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(4), task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(control.lock().unwrap().mode(), Mode::Viewing);
    tokio::join!(client.shutdown(), listener.shutdown());
}

// Exercise the actual fixed production port. A hosted run without a
// usable adapter must not turn either end-to-end check into a pass.
fn local_network() -> Option<Network> {
    let selected = Network::choices().into_iter().next();
    if selected.is_none() {
        assert!(
            std::env::var_os("GITHUB_ACTIONS").is_none(),
            "Missing private IPv4 test interface"
        );
    }
    selected
}

#[cfg(windows)]
#[test]
fn production_listener_port_is_available_on_the_selected_interface() {
    use nearview_core::p2p::PORT;
    use std::net::UdpSocket;
    let _serial = HOST_PORT.blocking_lock();
    let Some(n) = local_network() else {
        return;
    };
    // Log only error classes, never interface details or local addresses.
    for port in [49515, PORT] {
        let result = UdpSocket::bind((n.address, port));
        match &result {
            Ok(_) => println!("UDP {port} bind succeeded"),
            Err(e) => println!(
                "UDP {port} bind failed {:?} OS code {:?}",
                e.kind(),
                e.raw_os_error()
            ),
        }
        if port == PORT {
            assert!(result.is_ok(), "Production UDP bind failed");
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn local_share_owns_a_single_subnet_only_invitation_and_survives_closing_it() {
    let _serial = HOST_PORT.lock().await;
    let host = Key::generate();
    let viewer = Key::generate();
    // No socket may be created when the requested subnet isn't private.
    assert!(Node::local_enrollment(&host, "192.0.2.9", 24)
        .await
        .is_err());
    let Some(n) = local_network() else {
        eprintln!("No private IPv4 interface. Subnet rejection verified.");
        return;
    };
    tokio::time::timeout(Duration::from_secs(20), async {
        let pc = Node::local_host(
            &host,
            Destination::pin_only(viewer.id()),
            &n.address.to_string(),
            n.prefix,
        )
        .await
        .unwrap();
        assert!(pc.live_enrollment().is_err());
        let child = pc.local_invitation().unwrap();
        assert!(pc.local_invitation().is_err());
        let (code, _) = windows_ticket(&child).await.unwrap();
        let ticket = Invite::parse(&code).unwrap();
        assert!(!ticket.target().has_relay() && ticket.target().has_lan());
        let client = direct(&viewer, Role::Viewer).await;
        let ((), paired) = tokio::join!(
            async {
                let request = child.request().await.unwrap();
                assert_eq!(request.peer().id(), viewer.id());
                request.approve().await.unwrap();
            },
            client.enroll(&ticket, host.fingerprint())
        );
        child.shutdown().await;
        let peer = paired.unwrap();
        assert_eq!(peer.id(), pc.id());
        let (accepted, dialed) = tokio::join!(pc.accept(), client.dial(&peer));
        let socket = accepted.unwrap();
        let other = dialed.unwrap();
        assert_eq!(socket.authenticated_peer().id(), viewer.id());
        socket.close();
        other.close();
        tokio::join!(pc.shutdown(), client.shutdown());
    })
    .await
    .unwrap();
}

// The local share and a standalone local QR both use the documented host
// port. Serialize only these tests, never use a real user's data or desktop.
static HOST_PORT: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[test]
fn dashboard_pairs_while_live_and_removal_cuts_only_the_selected_viewer() {
    use nearview_core::input::Action;
    use nearview_host_windows::{
        host::{Host, Pair},
        roster::{Roster, Vault},
    };
    use zeroize::Zeroizing;
    type Bytes = Option<Zeroizing<Vec<u8>>>;
    #[derive(Clone, Default)]
    struct Storage(Arc<Mutex<Bytes>>);
    impl Vault for Storage {
        fn read(&self) -> Result<Option<Zeroizing<Vec<u8>>>> {
            Ok(self.0.lock().unwrap().clone())
        }
        fn replace(&mut self, x: &[u8]) -> Result<()> {
            *self.0.lock().unwrap() = Some(Zeroizing::new(x.to_vec()));
            Ok(())
        }
    }
    fn update_until(h: &mut Host, condition: impl Fn(&Host) -> bool) {
        let start = Instant::now();
        loop {
            h.update();
            if let Some(Pair::Failure(e)) = &h.pair {
                panic!("Pairing failed: {e}")
            }
            if condition(h) {
                return;
            }
            assert!(
                start.elapsed() < Duration::from_secs(12),
                "Dashboard timed out: {:?}",
                h.notice
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    fn add(
        h: &mut Host,
        runtime: &tokio::runtime::Runtime,
        key: &Key,
        kind: &str,
    ) -> (Arc<Node>, Destination) {
        h.open_pairing();
        assert_eq!(h.mode(), Mode::Viewing);
        update_until(h, |h| matches!(&h.pair, Some(Pair::Code(..))));
        let Some(Pair::Code(uri, _)) = &h.pair else {
            unreachable!()
        };
        let ticket = Invite::parse(uri).unwrap();
        assert_eq!(ticket.host_platform, Some(HostPlatform::Windows));
        assert!(!ticket.target().has_relay());
        let node = runtime.block_on(direct(key, Role::Viewer));
        let pin = h.fingerprint();
        let view = node.clone();
        let device = ViewerKind::named(kind);
        let pairing = runtime.spawn(async move { view.enroll_device(&ticket, pin, device).await });
        update_until(
            h,
            |h| matches!(&h.pair,Some(Pair::Review(d,t)) if d.id()==key.id() && t.name()==kind),
        );
        assert!(!h.viewers().iter().any(|d| d.peer.id() == key.id()));
        h.confirm();
        update_until(h, |h| matches!(&h.pair, Some(Pair::Paired(..))));
        h.cancel_pairing();
        let target = runtime.block_on(pairing).unwrap().unwrap();
        assert_eq!(target.fingerprint(), pin);
        (node, target)
    }
    fn start(h: &mut Host, client: &Arc<Node>, dest: &Destination) -> Viewer {
        let viewer = Viewer::connect_direct(
            client.clone(),
            Options {
                address: dest.saved(),
                peer: h.fingerprint(),
                port: 0,
                hevc: false,
                audio: true,
                returning: None,
            },
        )
        .unwrap();
        let received = std::cell::Cell::new(false);
        update_until(h, |h| {
            if let Some(e) = viewer.poll(8).unwrap() {
                match e {
                    Event::Video(frame) => viewer.video_result(frame.id, true, 0).unwrap(),
                    Event::Audio(block) => {
                        assert!(h.audio && !block.opus.is_empty());
                        viewer.audio_result(true, 1, 1).unwrap();
                        received.set(true);
                    }
                    Event::Ended(error) => panic!("Unexpected viewer exit {error:?}"),
                    Event::Access { epoch, .. } => assert_eq!(epoch, 0),
                    _ => {}
                }
            }
            h.progress().ready.is_some() && (!h.audio || received.get())
        });
        assert_eq!(h.mode(), Mode::Viewing);
        viewer
    }
    fn drag(h: &mut Host, viewer: &Viewer, machine: &Machine) {
        let scope = h.progress().ready.unwrap();
        h.approve(scope);
        assert_eq!(h.mode(), Mode::Control);
        let count = machine.events.lock().unwrap().len();
        update_until(h, |_| {
            if let Some(e) = viewer.poll(8).unwrap() {
                match e {
                    Event::Video(p) => viewer.video_result(p.id, true, 0).unwrap(),
                    Event::Access { epoch, held, .. } if epoch != 0 && held.is_empty() => viewer
                        .input(
                            epoch,
                            Gesture::Actions(vec![Action::Change(Control::Button(1), true)]),
                        )
                        .unwrap(),
                    Event::Ended(error) => panic!("Viewer exit {error:?}"),
                    _ => {}
                }
            }
            machine.events.lock().unwrap()[count..]
                .contains(&Stroke::Edge(Control::Button(1), true))
        });
    }
    let _serial = HOST_PORT.blocking_lock();
    let Some(n) = local_network() else {
        eprintln!("No private IPv4 interface available for the local pairing test.");
        return;
    };
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    let machine = Machine::default();
    let db = Storage::default();
    let (a, b) = (Key::generate(), Key::generate());
    let mut h = Host::new(
        Roster::open(db.clone()).unwrap(),
        Arc::new(machine.clone()),
        machine.clone(),
    )
    .unwrap();
    h.local = true;
    h.network = Some(n);
    h.audio = true;
    update_until(&mut h, |h| h.preview.is_some());
    assert!(h.viewers().is_empty() && !h.can_start());
    let (first, addr) = add(&mut h, &runtime, &a, "iphone");
    assert!(h.can_start());
    h.start();
    update_until(&mut h, |h| h.active() && !h.busy());
    let original = start(&mut h, &first, &addr);
    let old_scope = h.progress().ready.unwrap();
    assert!(h.progress().audio);
    h.mute_audio();
    assert!(!h.progress().audio);
    update_until(&mut h, |_| {
        machine.audio.load(Ordering::SeqCst) == usize::MAX
    });
    assert!(h.active());
    drag(&mut h, &original, &machine);
    let (second, next) = add(&mut h, &runtime, &b, "android_tablet");
    assert_eq!(h.viewers().len(), 2);
    assert!(h.progress().ready == Some(old_scope));
    assert_eq!(
        machine.events.lock().unwrap().last(),
        Some(&Stroke::Edge(Control::Button(1), false))
    );
    // Drain the first grant's held-key echo and the matching revoke.
    // No subsequent grant can use the previous connection-local epoch.
    update_until(&mut h, |_| {
        match original.poll(8).unwrap() {
            Some(Event::Video(p)) => original.video_result(p.id, true, 0).unwrap(),
            Some(Event::Access { epoch: 0, held, .. }) => {
                assert!(held.is_empty());
                return true;
            }
            Some(Event::Ended(error)) => panic!("Viewer exited during live pairing {error:?}"),
            _ => {}
        }
        false
    });
    drag(&mut h, &original, &machine);
    h.remove(&Destination::pin_only(a.id()));
    assert_eq!(h.mode(), Mode::Viewing);
    assert_eq!(
        machine.events.lock().unwrap().last(),
        Some(&Stroke::Edge(Control::Button(1), false))
    );
    update_until(&mut h, |h| h.progress().viewer.is_none());
    assert!(h.active());
    original.stop(Cutoff::Disconnect);
    let replacement = start(&mut h, &second, &next);
    h.approve(old_scope);
    assert_eq!(h.mode(), Mode::Viewing);
    assert_eq!(h.progress().ready.unwrap().peer, b.fingerprint());
    assert!(!h.audio && !h.progress().audio);
    assert_eq!(machine.audio.load(Ordering::SeqCst), usize::MAX);
    let restored = Roster::open(db).unwrap();
    assert_eq!(restored.viewers().len(), 1);
    assert!(restored.trusted(&Destination::pin_only(b.id())));
    h.stop();
    replacement.stop(Cutoff::Disconnect);
    runtime.block_on(async {
        tokio::join!(first.shutdown(), second.shutdown());
    });
}
