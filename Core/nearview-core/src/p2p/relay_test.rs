//! Test real encrypted relay transport with UDP unavailable. The ephemeral
//! loopback CA exists only in this test. No DNS publication or system trust edits.
use super::*;
use crate::wire::{Kind, Packet};
use iroh_relay::{
    server::{testing, CertConfig, RelayConfig, RelayUrls, Server, ServerConfig, TlsConfig},
    tls::CaTlsConfig,
};
use std::net::{Ipv4Addr, TcpListener};

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn local_tls_relay_when_udp_is_unavailable() {
    timeout(Duration::from_secs(20), async {
        let (roots, server_config) = testing::self_signed_tls_certs_and_config();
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

        let via_tls = |builder: iroh::endpoint::Builder| {
            builder
                .clear_ip_transports()
                .ca_tls_config(CaTlsConfig::custom_roots(roots.clone()))
        };
        let policy = Policy::parse(&url).unwrap();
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
        assert_eq!(destination.relay.as_ref().unwrap().to_string(), url);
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
            let path = client.sample().unwrap();
            assert_eq!(path.kind, PathKind::Relay);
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
