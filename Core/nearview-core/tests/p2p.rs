//! Real UDP sockets and QUIC. These tests do not publish endpoint identities,
//! need a hosted relay, or inject OS input.
use nearview_core::{
    p2p::{Destination, Invite, Key, Lane, Node, PathKind, Policy, Role, PREFIX},
    pairing::{unix_time, ViewerKind},
    wire::{Kind, Packet},
    Error,
};
use std::{sync::Arc, time::Duration};
use tokio::time::timeout;

async fn local(key: &Key, role: Role) -> Arc<Node> {
    Node::bind(key, Policy::DirectOnly, role, 0).await.unwrap()
}

#[test]
fn saved_identity_and_policy_are_strict() {
    let key = Key::generate();
    let reloaded = Key::load(&*key.record()).unwrap();
    assert_eq!(key.fingerprint(), reloaded.fingerprint());
    for invalid in [&[0; 32][..], &[4; 31], &[2; 33]] {
        assert!(Key::load(invalid).is_err());
    }
    assert!(matches!(Policy::parse("auto"), Ok(Policy::Auto)));
    assert!(matches!(
        Policy::parse("direct_only"),
        Ok(Policy::DirectOnly)
    ));
    assert!(matches!(
        Policy::parse("https://relay.invalid:4567"),
        Ok(Policy::Custom(_))
    ));
    for malformed in [
        "",
        "https://one.invalid\n",
        "https://one.invalid\nhttp://two.invalid",
        "https://one.invalid\nhttps://ONE.invalid/",
        "http://relay.invalid",
        "https://relay.invalid:0",
        "https://name@invalid",
        "https://relay.invalid/api",
        "https://relay.invalid/?id=123",
        "https://relay.invalid/#x",
        "https://relay.invalid//",
        "https://relay.invalid\\test",
        "https://relay.invalid/%2f",
    ] {
        assert!(Policy::parse(malformed).is_err());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn enrollment_pin_expiry_single_use_and_denial() {
    let mac = Key::generate();
    let phone = Key::generate();
    let host = local(&mac, Role::Enrollment).await;
    let viewer = local(&phone, Role::Viewer).await;
    let qr = host.issue().await.unwrap();
    assert!(qr.starts_with(PREFIX));
    let ticket = Invite::parse(&qr).unwrap();
    let dest = ticket.target();
    assert!(dest.has_lan() && !dest.has_relay());
    assert_eq!(dest.fingerprint(), mac.fingerprint());
    assert!(host.issue().await.is_err());
    assert!(Invite::parse_at(&qr, ticket.expires()).is_err());
    assert!(Invite::parse_at(&qr, unix_time().unwrap() - 130).is_err());
    assert!(Invite::parse(&format!("{}=", qr.as_str())).is_err());
    assert!(Invite::parse(&dest.saved()).is_err());
    assert!(Destination::restore(&qr).is_err());
    assert!(Destination::restore(&(dest.saved() + "A")).is_err());
    assert!(viewer.enroll(&ticket, phone.fingerprint()).await.is_err());
    let ((), attempt) = tokio::join!(
        async {
            let pending = host.request().await.unwrap();
            assert_eq!(pending.peer().id(), phone.id());
            assert!(pending.current());
            pending.deny();
        },
        viewer.enroll(&ticket, mac.fingerprint())
    );
    assert!(attempt.is_err());
    assert!(matches!(host.request().await, Err(Error::Expired)));
    tokio::join!(host.shutdown(), viewer.shutdown());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn enrollment_proof_binds_viewer_and_never_opens_a_desktop() {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
    let mac = Key::generate();
    let host = local(&mac, Role::Enrollment).await;
    let viewer = local(&Key::generate(), Role::Viewer).await;
    let qr = host.issue().await.unwrap();
    let mut payload = B64.decode(qr.strip_prefix(PREFIX).unwrap()).unwrap();
    *payload.last_mut().unwrap() ^= 1;
    let wrong = Invite::parse(&(PREFIX.to_owned() + &B64.encode(payload))).unwrap();
    assert!(host.accept().await.is_err());
    let request = tokio::spawn({
        let host = host.clone();
        async move { host.request().await }
    });
    assert!(viewer.enroll(&wrong, mac.fingerprint()).await.is_err());
    assert!(!request.is_finished());
    let valid = Invite::parse(&qr).unwrap();
    let ((), result) = tokio::join!(
        async {
            let pending = request.await.unwrap().unwrap();
            assert_eq!(pending.peer().id(), viewer.id());
            pending.approve().await.unwrap()
        },
        viewer.enroll(&valid, mac.fingerprint())
    );
    assert_eq!(result.unwrap().id(), mac.id());
    tokio::join!(host.shutdown(), viewer.shutdown());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn unknown_id_rejected_then_five_armed_reconnects() {
    timeout(Duration::from_secs(30), async {
        let mac = Key::generate();
        let phone = Key::generate();
        let enrollment = local(&mac, Role::Enrollment).await;
        let viewer = local(&phone, Role::Viewer).await;
        let ticket = Invite::parse(&enrollment.issue().await.unwrap()).unwrap();
        let (peer, server) = tokio::join!(
            async {
                let r = enrollment.request().await.unwrap();
                let peer = Destination::restore(&r.peer().saved()).unwrap();
                r.approve().await.unwrap();
                peer
            },
            viewer.enroll(&ticket, mac.fingerprint())
        );
        assert_eq!(server.unwrap().id(), mac.id());
        tokio::join!(enrollment.shutdown(), viewer.shutdown());
        let armed = local(&mac, Role::Host(peer)).await;
        let addr = Destination::restore(&armed.destination().await.unwrap().saved()).unwrap();
        let alien = local(&Key::generate(), Role::Viewer).await;
        let mut accept = {
            let armed = armed.clone();
            tokio::spawn(async move { armed.accept().await })
        };
        assert!(alien.dial(&addr).await.is_err());
        assert!(!accept.is_finished());
        alien.shutdown().await;
        for cycle in 1..=5u64 {
            let viewer = local(&Key::load(&*phone.record()).unwrap(), Role::Viewer).await;
            let client = viewer.dial(&addr).await.unwrap();
            let host = accept.await.unwrap().unwrap();
            let session = cycle;
            let hello = Packet::new(Kind::Hello, session, 1, [0xff, 0xff]).unwrap();
            client.send(&hello).await.unwrap();
            assert_eq!(host.receive(Lane::Primary).await.unwrap(), hello);
            assert!(host.send(&hello).await.is_err());
            assert!(client
                .write(Lane::Audio, &hello.encode().unwrap(), 0)
                .await
                .is_err());
            let picture = Packet::new(Kind::Picture, session, 2, vec![1; 220_000]).unwrap();
            let video = tokio::spawn({
                let host = host.clone();
                async move {
                    host.write(Lane::Primary, &picture.encode().unwrap(), 1200)
                        .await
                }
            });
            tokio::task::yield_now().await;
            if cycle == 1 {
                use nearview_core::{
                    input::{Action, Control},
                    pipeline::Movement,
                };
                assert!(client.pointer_supported() && host.pointer_supported());
                let send = |seq| {
                    let m = Movement {
                        absolute: false,
                        token: 5,
                        sequence: seq,
                        barrier: 0,
                        x: seq as i32,
                        y: -64,
                    };
                    assert!(client.send_pointer(&m.wire()));
                };
                assert!(!client.send_pointer(&[0; 25]));
                for seq in [1, 3] {
                    send(seq);
                    assert_eq!(
                        Movement::decode(&host.read_pointer().await.unwrap())
                            .unwrap()
                            .sequence,
                        seq
                    );
                }
                send(2);
                assert!(timeout(Duration::from_millis(24), host.read_pointer())
                    .await
                    .is_err());
                send(4);
                assert_eq!(
                    Movement::decode(&host.read_pointer().await.unwrap())
                        .unwrap()
                        .sequence,
                    4
                );
                // Saturate the best-effort lane with no reader during a paced
                // picture. Key/button edges must still get through in order.
                for seq in 5..1005 {
                    send(seq);
                }
                for key in [Control::Key(4), Control::Button(1)] {
                    for down in [true, false] {
                        let edge = Action::Change(key, down)
                            .packet(session, 5, 1, 1006)
                            .unwrap();
                        client.send(&edge).await.unwrap();
                        assert_eq!(host.receive(Lane::Control).await.unwrap(), edge);
                    }
                }
                assert!(!video.is_finished());
            }
            for (kind, lane, len) in [
                (Kind::Opus, Lane::Audio, 15),
                (Kind::TextConsent, Lane::Clipboard, 8),
                (Kind::Revoke, Lane::Control, 8),
            ] {
                let packet = Packet::new(kind, session, 2, vec![5; len]).unwrap();
                host.send(&packet).await.unwrap();
                assert_eq!(client.receive(lane).await.unwrap(), packet);
            }
            assert!(!video.is_finished());
            let path = host.sample().unwrap();
            assert!(matches!(path.kind, PathKind::Lan | PathKind::Direct));
            assert!(path.rtt_ms > 0. && path.minimum_ms <= path.rtt_ms && path.queue_ms >= 0.);
            viewer.notify_network_change().await;
            let release = Packet::new(Kind::Release, session, 3, []).unwrap();
            client.send(&release).await.unwrap();
            assert_eq!(host.receive(Lane::Control).await.unwrap(), release);
            client.close();
            assert!(host.receive(Lane::Control).await.is_err());
            assert!(video.await.unwrap().is_err());
            viewer.shutdown().await;
            accept = {
                let armed = armed.clone();
                tokio::spawn(async move { armed.accept().await })
            };
        }
        armed.shutdown().await;
        assert!(matches!(accept.await.unwrap(), Err(Error::Stopped)));
    })
    .await
    .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn shutdown_releases_port_with_retained_owner() {
    use std::net::{Ipv4Addr, UdpSocket};
    let port = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let key = Key::generate();
    let old = Node::bind(&key, Policy::DirectOnly, Role::Enrollment, port)
        .await
        .unwrap();
    old.shutdown().await;
    let new = Node::bind(&key, Policy::DirectOnly, Role::Enrollment, port)
        .await
        .unwrap();
    assert!(old.issue().await.is_err());
    assert_eq!(old.id(), new.id());
    new.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn immediate_restart_keeps_the_same_port_and_fails_closed_if_busy() {
    use std::net::{Ipv4Addr, UdpSocket};
    let key = Key::generate();
    let occupy = || UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).unwrap();
    let draining = occupy();
    let port = draining.local_addr().unwrap().port();
    let restart = Node::bind(&key, Policy::DirectOnly, Role::Enrollment, port);
    let (new, ()) = tokio::join!(restart, async move {
        tokio::time::sleep(Duration::from_millis(140)).await;
        drop(draining);
    });
    let new = new.unwrap();
    assert!(UdpSocket::bind((Ipv4Addr::UNSPECIFIED, port)).is_err());
    new.shutdown().await;

    let busy = occupy();
    let port = busy.local_addr().unwrap().port();
    let blocked = timeout(
        Duration::from_secs(4),
        Node::bind(&key, Policy::DirectOnly, Role::Enrollment, port),
    )
    .await
    .unwrap();
    assert!(matches!(blocked, Err(Error::Transport)));
    drop(busy);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn live_pairing_preserves_first_session_removal_and_view_only_handoff() {
    use nearview_core::approval::InteractiveLease;
    use nearview_core::pairing::{HostPlatform, Invitation};
    timeout(Duration::from_secs(32), async {
        let host_key = Key::generate();
        let a = Key::generate();
        let b = Key::generate();
        let c = Key::generate();
        let initial = local(&host_key, Role::Enrollment).await;
        let phone = local(&a, Role::Viewer).await;
        let code = initial.issue().await.unwrap();
        let ticket = Invite::parse(&code).unwrap();
        assert!(ticket.host_platform.is_none());
        let legacy = Invitation::issue(
            vec!["10.0.0.2".into()],
            49514,
            host_key.fingerprint(),
            unix_time().unwrap(),
        )
        .unwrap();
        for kind in [
            HostPlatform::Macos,
            HostPlatform::Windows,
            HostPlatform::Linux,
            HostPlatform::Unknown,
        ] {
            let suffix = format!("?host_platform={}", kind.name());
            let mut tagged = code.to_string();
            tagged.push_str(&suffix);
            let parsed = Invite::parse(&tagged).unwrap();
            assert_eq!(parsed.host_platform, Some(kind));
            assert_eq!(parsed.target().id(), ticket.target().id());
            assert_eq!(parsed.code().as_str(), tagged);
            let mut v1 = legacy.compact().to_string();
            v1.push_str(&suffix);
            let parsed = Invitation::parse(&v1, unix_time().unwrap()).unwrap();
            assert_eq!(parsed.host_platform, Some(kind));
            assert_eq!(parsed.host(), host_key.fingerprint());
            assert_eq!(parsed.compact().as_str(), v1);
        }
        for suffix in [
            "?host_platform=linux&extra=1",
            "?host_platform=",
            "?host_platform=other",
            "?foo=macos",
        ] {
            assert!(Invite::parse(&(code.to_string() + suffix)).is_err());
        }
        let (first, enrolled) = tokio::join!(
            async {
                let pending = initial.request().await.unwrap();
                assert_eq!(pending.viewer_kind().name(), "unknown");
                let saved = pending.peer().saved();
                pending.approve().await.unwrap();
                Destination::restore(&saved).unwrap()
            },
            phone.enroll(&ticket, host_key.fingerprint())
        );
        enrolled.unwrap();
        tokio::join!(initial.shutdown(), phone.shutdown());

        // Start from one old saved record. Add two more while A is in Control.
        let host = local(&host_key, Role::Host(first.clone())).await;
        let address = host.destination().await.unwrap();
        let phone = local(&a, Role::Viewer).await;
        let (incoming, client) = tokio::join!(host.accept(), phone.dial(&address));
        let incoming = incoming.unwrap();
        let client = client.unwrap();
        let mut approval = InteractiveLease::default();
        assert!(approval.remember(5, incoming.authenticated_peer().fingerprint()));
        let mut saved = vec![first];
        for (other, name) in [(&b, "ipad"), (&c, "android_tablet")] {
            let kind = ViewerKind::named(name);
            let invitation = host.live_enrollment().unwrap();
            assert!(host.live_enrollment().is_err());
            let ticket = Invite::parse(&invitation.issue().await.unwrap()).unwrap();
            let viewer = local(other, Role::Viewer).await;
            let (next, paired) = tokio::join!(
                async {
                    let request = invitation.request().await.unwrap();
                    assert_eq!(request.viewer_kind().name(), name);
                    let dest = Destination::restore(&request.peer().saved()).unwrap();
                    request.approve().await.unwrap();
                    dest
                },
                viewer.enroll_device(&ticket, host_key.fingerprint(), kind)
            );
            assert_eq!(paired.unwrap().id(), host_key.id());
            assert_eq!(next.id(), other.id());
            assert!(invitation.request().await.is_err());
            saved.push(next);
            host.set_viewers(&saved).unwrap();
            tokio::join!(invitation.shutdown(), viewer.shutdown());
            assert!(approval.permits(5, incoming.authenticated_peer().fingerprint()));
        }
        let hello = Packet::new(Kind::Hello, 1, 1, [0xff, 0xff]).unwrap();
        client.send(&hello).await.unwrap();
        assert_eq!(incoming.receive(Lane::Primary).await.unwrap(), hello);
        let contender = local(&b, Role::Viewer).await;
        assert!(contender.dial(&address).await.is_err());
        contender.shutdown().await;
        incoming.close();
        phone.shutdown().await;
        assert_eq!(saved.len(), 3);
        host.set_viewers(&saved[1..]).unwrap();
        let removed = local(&a, Role::Viewer).await;
        let accepted = tokio::spawn({
            let host = host.clone();
            async move { host.accept().await }
        });
        assert!(removed.dial(&address).await.is_err());
        assert!(!accepted.is_finished());
        removed.shutdown().await;
        let tablet = local(&b, Role::Viewer).await;
        let connection = tablet.dial(&address).await.unwrap();
        let second = accepted.await.unwrap().unwrap();
        assert_eq!(second.authenticated_peer().id(), b.id());
        assert!(!approval.permits(5, second.authenticated_peer().fingerprint()));
        assert!(!approval.permits(5, a.fingerprint()));
        connection.close();
        second.close();
        tablet.shutdown().await;
        let laptop = local(&c, Role::Viewer).await;
        let (third, receiver) = tokio::join!(host.accept(), laptop.dial(&address));
        assert_eq!(third.unwrap().authenticated_peer().id(), c.id());
        receiver.unwrap().close();
        let child = host.live_enrollment().unwrap();
        child.issue().await.unwrap();
        let (stopped, ()) = tokio::join!(child.request(), host.shutdown());
        assert!(stopped.is_err());
        laptop.shutdown().await;
    })
    .await
    .unwrap();
}

#[test]
fn viewer_hints_are_bounded_to_fixed_platforms() {
    for (tag, name) in [
        "unknown",
        "iphone",
        "ipad",
        "android_phone",
        "android_tablet",
        "mac",
        "windows",
        "linux",
    ]
    .into_iter()
    .enumerate()
    {
        assert_eq!(ViewerKind::named(name).tag() as usize, tag);
        assert_eq!(ViewerKind::from_tag(tag as u8).name(), name);
    }
    assert_eq!(ViewerKind::named("unrecognized").tag(), 0);
    assert_eq!(ViewerKind::from_tag(255).name(), "unknown");
}
