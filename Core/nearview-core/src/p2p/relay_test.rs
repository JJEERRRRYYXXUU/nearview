//! Test real encrypted relay transport with UDP unavailable. The ephemeral
//! loopback CA exists only in this test. No DNS publication or system trust edits.
use super::*;
use crate::{
    approval::InteractiveLease,
    input::{Action, Control},
    session::{Event, Gesture, Options, Viewer},
    wire::{capability as cap, Geometry, Kind, Packet, Revision},
};
use iroh_relay::{
    server::{testing, CertConfig, RelayConfig, RelayUrls, Server, ServerConfig, TlsConfig},
    tls::CaTlsConfig,
};
use std::net::{Ipv4Addr, TcpListener};

async fn serve(server_config: rustls::ServerConfig) -> (Server, String) {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let url = format!("https://{}/", listener.local_addr().unwrap());
    let tls =
        TlsConfig::from_https_listener(listener, CertConfig::Manual { server_config }).unwrap();
    let mut config = RelayConfig::new((Ipv4Addr::LOCALHOST, 0));
    config.tls = Some(tls);
    config.relay_urls = Some(RelayUrls::new([url.parse().unwrap()]).unwrap());
    let mut server = ServerConfig::default();
    server.relay = Some(config);
    let relay = Server::spawn(server).await.unwrap();
    (relay, url)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn local_tls_relay_when_udp_is_unavailable() {
    timeout(Duration::from_secs(20), async {
        let (roots, server_config) = testing::self_signed_tls_certs_and_config();
        let (relay, url) = serve(server_config).await;
        let via_tls = |builder: iroh::endpoint::Builder| {
            builder
                .clear_ip_transports()
                .ca_tls_config(CaTlsConfig::custom_roots(roots.clone()))
        };
        // The first origin is unreachable. The second must carry even
        // the very first session when no direct IP transport exists.
        let closed = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let down = format!("https://{}/", closed.local_addr().unwrap());
        drop(closed);
        let policy = Policy::parse(&format!("{down}\n{url}")).unwrap();
        let Policy::Custom(list) = &policy else {
            panic!()
        };
        let mut store = rustls::RootCertStore::empty();
        store.add(roots[0].clone()).unwrap();
        let measurements = probe::probe_list(list, store).await.unwrap();
        assert_eq!(measurements[0], Probe::default());
        assert!(measurements[1].reachable && measurements[1].rtt_ms.is_some());
        assert!(!probe_relays(std::slice::from_ref(&url)).await.unwrap()[0].reachable);
        assert_eq!(list.map().urls::<Vec<_>>().len(), 2);
        let phone = Key::generate();
        let mac = Key::generate();
        let host = Node::bind_with(
            &mac,
            policy.clone(),
            Role::Host(Destination::pin_only(phone.id())),
            0,
            via_tls,
        )
        .await
        .unwrap();
        let viewer = Node::bind_with(&phone, policy, Role::Viewer, 0, via_tls)
            .await
            .unwrap();
        let a = host.endpoint().unwrap();
        let b = viewer.endpoint().unwrap();
        tokio::join!(a.online(), b.online());
        let destination = host.destination().await.unwrap();
        assert!(!destination.has_lan() && destination.has_relay());
        assert_eq!(destination.custom_relays(), vec![down, url]);
        let saved = destination.saved();
        let ticket = Invite::issue(destination.clone()).unwrap().code();
        assert!(ticket.starts_with(MULTI_PREFIX) && ticket.len() <= 1024);
        assert_eq!(Invite::parse(&ticket).unwrap().target().saved(), saved);
        assert_eq!(
            Destination::restore(&saved).unwrap().custom_relays(),
            destination.custom_relays()
        );
        assert!(Invite::parse(&ticket.replace(MULTI_PREFIX, PREFIX)).is_err());
        let offline = Node::bind(&Key::generate(), Policy::DirectOnly, Role::Viewer, 0)
            .await
            .unwrap();
        assert!(matches!(offline.remote(&destination), Err(Error::Endpoint)));
        offline.shutdown().await;

        for session in [7, 8] {
            let (accepted, connected) = tokio::join!(host.accept(), viewer.dial(&destination));
            let (server, client) = (accepted.unwrap(), connected.unwrap());
            let original = Packet::new(Kind::Hello, session, 1, [0, 1]).unwrap();
            client.send(&original).await.unwrap();
            assert_eq!(server.receive(Lane::Primary).await.unwrap(), original);
            server
                .send(&Packet::new(Kind::Opus, session, 1, vec![7; 22]).unwrap())
                .await
                .unwrap();
            assert_eq!(client.receive(Lane::Audio).await.unwrap().kind, Kind::Opus);
            // Cross two sampling intervals over real TLS with UDP disabled.
            // Relative input and changed-position replies alone must not
            // move the host video estimate, including its minimum.
            let before = server.sample().unwrap();
            for sequence in 1_u32..=12 {
                let point = crate::pipeline::Movement {
                    token: session,
                    sequence,
                    barrier: 0,
                    absolute: false,
                    x: 64 * i32::try_from(sequence).unwrap(),
                    y: 0,
                };
                assert!(client.send_pointer(&point.wire()));
                let bytes = timeout(Duration::from_secs(2), server.read_pointer())
                    .await
                    .unwrap()
                    .unwrap();
                assert_eq!(bytes, point.wire());
                if sequence % 4 == 0 {
                    let body = [
                        (400_000 + sequence).to_be_bytes().as_slice(),
                        &500_000_u32.to_be_bytes(),
                        &1238_u16.to_be_bytes(),
                        &800_u16.to_be_bytes(),
                        &sequence.to_be_bytes(),
                    ]
                    .concat();
                    let reply = Packet::new(Kind::Cursor, session, point.token, body).unwrap();
                    server.send(&reply).await.unwrap();
                    assert_eq!(client.receive(Lane::Control).await.unwrap(), reply);
                }
                tokio::time::sleep(Duration::from_millis(17)).await;
            }
            let after = server.sample().unwrap();
            assert_eq!(before.kind, PathKind::CustomRelay);
            assert_eq!(after.kind, before.kind);
            assert_eq!(after.rtt_ms, before.rtt_ms);
            assert_eq!(after.minimum_ms, before.minimum_ms);
            assert_eq!(after.queue_ms, before.queue_ms);
            assert_eq!(after.loss, 0.);
            let path = client.sample().unwrap();
            assert_eq!(path.kind, PathKind::CustomRelay);
            assert!(path.rtt_ms >= path.minimum_ms && path.minimum_ms > 0.);
            client.close();
            server.close();
        }
        tokio::join!(viewer.shutdown(), host.shutdown());
        relay.shutdown().await.unwrap();
    })
    .await
    .unwrap();
}

// Exercise the viewer's actual session and admission ledger, including the
// generation challenge required to return to an existing attended share.
async fn next_event(viewer: &Viewer) -> Event {
    loop {
        if let Some(event) = viewer.poll(0).unwrap() {
            if !matches!(event, Event::Path { .. } | Event::AudioOff) {
                return event;
            }
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

async fn admit(host: &Arc<Node>, generation: u64) -> (Arc<Pipes>, u64) {
    let link = host.accept().await.unwrap();
    let hello = link.receive(Lane::Primary).await.unwrap();
    assert_eq!(hello.kind, Kind::Hello);
    let id = hello.session;
    let challenge = Packet::new(Kind::Sharing, id, 1, generation.to_be_bytes()).unwrap();
    link.send(&challenge).await.unwrap();
    assert_eq!(link.receive(Lane::Primary).await.unwrap(), challenge);
    let flags = cap::REQUIRED | cap::INPUT | cap::FEEDBACK | cap::AUDIO | cap::SESSION;
    let view = Geometry::new(3, 800, 600).unwrap();
    link.send(&Revision::V3.reply(id, view, flags).unwrap())
        .await
        .unwrap();
    let join = link.receive(Lane::Control).await.unwrap();
    assert_eq!(join.kind, Kind::FeedbackJoin);
    link.send(&join).await.unwrap();
    assert_eq!(
        link.receive(Lane::Audio).await.unwrap().kind,
        Kind::AudioJoin
    );
    assert_eq!(link.sample().unwrap().kind, PathKind::CustomRelay);
    (link, id)
}

/// Keep the host armed through loss of the serving region. The ticket,
/// endpoint keys and both live Endpoint instances must remain unchanged.
#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn armed_host_can_reconnect_after_home_relay_loss() {
    timeout(Duration::from_secs(45), async {
        let (roots, tls) = testing::self_signed_tls_certs_and_config();
        let (one, first) = serve(tls.clone()).await;
        let (two, second) = serve(tls).await;
        let via_tls = |builder: iroh::endpoint::Builder| {
            builder
                .clear_ip_transports()
                .ca_tls_config(CaTlsConfig::custom_roots(roots.clone()))
        };
        let policy = Policy::parse(&format!("{first}\n{second}")).unwrap();
        let phone = Key::generate();
        let host = Node::bind_with(
            &Key::generate(),
            policy.clone(),
            Role::Host(Destination::pin_only(phone.id())),
            0,
            via_tls,
        )
        .await
        .unwrap();
        let viewer = Node::bind_with(&phone, policy, Role::Viewer, 0, via_tls)
            .await
            .unwrap();
        let a = host.endpoint().unwrap();
        let b = viewer.endpoint().unwrap();
        tokio::join!(a.online(), b.online());
        let saved = host.destination().await.unwrap().saved();
        let mut relays = [(first, one), (second, two)]
            .into_iter()
            .collect::<std::collections::BTreeMap<_, _>>();
        let open = |returning| {
            Viewer::connect_direct(
                viewer.clone(),
                Options {
                    peer: Destination::restore(&saved).unwrap().fingerprint(),
                    address: saved.clone(),
                    port: 0,
                    hevc: false,
                    audio: true,
                    returning,
                },
            )
            .unwrap()
        };

        let original = open(None);
        let (link, id) = admit(&host, 7).await;
        assert!(matches!(
            next_event(&original).await,
            Event::Connected {
                sharing: Some(7),
                ..
            }
        ));
        // One local decision. Node::accept has checked the full endpoint
        // against the armed listener's pin before either admission.
        let mut approval = InteractiveLease::default();
        assert!(approval.remember(7, phone.fingerprint()));
        let grant = [2u64.to_be_bytes(), 3u64.to_be_bytes()].concat();
        link.send(&Packet::new(Kind::Grant, id, 1, grant).unwrap())
            .await
            .unwrap();
        let Event::Access { epoch, .. } = next_event(&original).await else {
            panic!("expected grant")
        };
        assert_ne!(epoch, 0);
        let modifier = Control::Key(225);
        original
            .input(
                epoch,
                Gesture::Actions(vec![Action::Change(modifier, true)]),
            )
            .unwrap();
        assert!(
            matches!(next_event(&original).await, Event::Access { held, .. } if held == [modifier])
        );
        let route = relays
            .keys()
            .find(|key| link.carries(&key.parse().unwrap()))
            .unwrap()
            .clone();
        relays.remove(&route).unwrap().shutdown().await.unwrap();
        let ended = timeout(Duration::from_secs(8), next_event(&original))
            .await
            .unwrap();
        assert!(matches!(
            ended,
            Event::Ended(Error::Transport | Error::Timeout)
        ));
        assert_eq!(
            original.input(epoch, Gesture::ReleaseHeld),
            Err(Error::ViewOnly)
        );
        link.close();
        while !a
            .addr()
            .relay_urls()
            .any(|url| relays.contains_key(&url.to_string()))
        {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        let returning = open(Some(7));
        let (link, new_id) = admit(&host, 7).await;
        assert_ne!(id, new_id);
        assert!(link.carries(&relays.keys().next().unwrap().parse().unwrap()));
        assert!(matches!(
            next_event(&returning).await,
            Event::Connected {
                sharing: Some(7),
                ..
            }
        ));
        assert_eq!(
            returning.input(epoch, Gesture::ReleaseHeld),
            Err(Error::ViewOnly)
        );
        // A new connection starts in View Only even with a live approval.
        // The approval lets the host issue a new grant, never replay the old one.
        assert!(approval.permits(7, Destination::pin_only(viewer.id()).fingerprint()));
        let fresh = [4u64.to_be_bytes(), 3u64.to_be_bytes()].concat();
        link.send(&Packet::new(Kind::Grant, new_id, 1, fresh).unwrap())
            .await
            .unwrap();
        let Event::Access {
            epoch: replacement,
            held,
            ..
        } = next_event(&returning).await
        else {
            panic!("expected a new grant over the surviving relay")
        };
        assert!(held.is_empty() && replacement != 0 && replacement != epoch);
        assert_eq!(
            returning.input(epoch, Gesture::ReleaseHeld),
            Err(Error::ViewOnly)
        );
        returning
            .input(replacement, Gesture::Chord(vec![224, 6]))
            .unwrap();
        assert!(
            matches!(next_event(&returning).await, Event::Access { held, .. } if held.is_empty())
        );
        link.send(&Packet::new(Kind::Opus, new_id, 1, vec![7; 22]).unwrap())
            .await
            .unwrap();
        assert!(matches!(next_event(&returning).await, Event::Audio(_)));
        approval.finish();
        assert!(!approval.permits(7, phone.fingerprint()));
        link.send(&Packet::new(Kind::EndSharing, new_id, 1, []).unwrap())
            .await
            .unwrap();
        assert!(matches!(
            next_event(&returning).await,
            Event::Ended(Error::Stopped)
        ));
        link.close();
        tokio::join!(viewer.shutdown(), host.shutdown());
        for relay in relays.into_values() {
            relay.shutdown().await.unwrap();
        }
    })
    .await
    .expect("an armed endpoint must recover without manual policy changes");
}
