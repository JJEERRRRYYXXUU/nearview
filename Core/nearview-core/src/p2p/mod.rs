//! Nearview v3. Separate ALPNs prevent a pairing connection from ever
//! becoming a desktop session. No transport endpoint is started at login.
use crate::{
    pairing::{unix_time, Pin, ViewerKind},
    Error, Result,
};
use hmac::Mac;
use iroh::{
    endpoint::{presets, Connection, QuicTransportConfig, RecvStream, SendStream},
    Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode, RelayUrl, SecretKey,
};
use std::{
    sync::{
        atomic::{AtomicBool, Ordering::SeqCst},
        Arc, OnceLock,
    },
    time::Duration,
};
use tokio::time::{timeout, Instant};
use zeroize::Zeroizing;
mod address;
mod admission;
mod failover;
mod probe;
pub use probe::{probe_relays, Probe};
#[cfg(any(test, target_os = "android"))]
mod android_dns;
#[cfg(all(test, target_os = "macos"))]
mod relay_test;
mod streams;
pub use address::{Destination, Invite, Policy, RelayList, MULTI_PREFIX, PORT, PREFIX, SAVED};
pub use streams::{Lane, PathKind, PathSample, Pipes};
fn is_lan(ip: std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(a) => a.is_private(),
        // An overlay interface is never a LAN hint for a no-VPN pairing.
        std::net::IpAddr::V6(a) => {
            a.is_unique_local() && a.segments()[..3] != [0xfd7a, 0x115c, 0xa1e0]
        }
    }
}
const SESSION_ALPN: &[u8] = b"nearview/3";
const PAIR_ALPN: &[u8] = b"nearview/pair/3";

pub struct Key(SecretKey);
impl Key {
    pub fn generate() -> Self {
        Self(SecretKey::generate())
    }
    pub fn load(bytes: &[u8]) -> Result<Self> {
        let seed: &[u8; 32] = bytes.try_into().map_err(|_| Error::Trust)?;
        if seed == &[0; 32] {
            return Err(Error::Trust);
        }
        Ok(Self(SecretKey::from_bytes(seed)))
    }
    pub fn record(&self) -> Zeroizing<[u8; 32]> {
        Zeroizing::new(self.0.to_bytes())
    }
    pub fn id(&self) -> EndpointId {
        self.0.public()
    }
    pub fn fingerprint(&self) -> Pin {
        Pin::certificate(self.id().as_bytes())
    }
}

pub enum Role {
    Viewer,
    Enrollment,
    Host(Destination),
}

/// A host admits only previously enrolled full endpoint identities.
/// Shutdown interrupts any pending operation, including waiting for approval.
pub struct Node {
    id: EndpointId,
    ep: std::sync::Mutex<Option<Endpoint>>,
    policy: Policy,
    role: Role,
    admission: admission::Admission,
    invite: OnceLock<Invite>,
    consumed: AtomicBool,
    closing: AtomicBool,
}
impl Node {
    /// Supply the same local UDP port for enrollment and sharing if including
    /// a private hint. Zero chooses an ephemeral port for outgoing connections.
    pub async fn bind(key: &Key, policy: Policy, role: Role, port: u16) -> Result<Arc<Self>> {
        Self::bind_with(key, policy, role, port, |builder| builder).await
    }

    async fn bind_with(
        key: &Key,
        policy: Policy,
        role: Role,
        port: u16,
        configure: impl Fn(iroh::endpoint::Builder) -> iroh::endpoint::Builder,
    ) -> Result<Arc<Self>> {
        Self::bind_endpoint(key, policy, role, port, None, configure).await
    }

    /// Local Wi-Fi's optional second listener. No wildcard socket, relay,
    /// default route, directory publication or automatic invitations.
    /// A local invitation requires its own explicit, subnet-bound call.
    pub async fn local_host(
        key: &Key,
        peer: Destination,
        address: &str,
        prefix: u8,
    ) -> Result<Arc<Self>> {
        let local = admission::LocalSubnet::new(address, prefix)?;
        Self::bind_endpoint(
            key,
            Policy::DirectOnly,
            Role::Host(peer),
            PORT,
            Some(local),
            |b| b,
        )
        .await
    }

    /// A user-opened, short-lived invitation bound to a single private
    /// interface. Never turn a local invitation into an anywhere endpoint.
    pub async fn local_enrollment(key: &Key, address: &str, prefix: u8) -> Result<Arc<Self>> {
        let local = admission::LocalSubnet::new(address, prefix)?;
        Self::bind_endpoint(
            key,
            Policy::DirectOnly,
            Role::Enrollment,
            PORT,
            Some(local),
            |b| b,
        )
        .await
    }

    async fn bind_endpoint(
        key: &Key,
        policy: Policy,
        role: Role,
        port: u16,
        local: Option<admission::LocalSubnet>,
        configure: impl Fn(iroh::endpoint::Builder) -> iroh::endpoint::Builder,
    ) -> Result<Arc<Self>> {
        let protocols = match &role {
            Role::Viewer => vec![],
            Role::Host(target) => {
                if target.id == key.id() {
                    return Err(Error::Trust);
                }
                vec![SESSION_ALPN.to_vec()]
            }
            Role::Enrollment => vec![PAIR_ALPN.to_vec()],
        };
        let transport = QuicTransportConfig::builder()
            .max_concurrent_bidi_streams(4u32.into())
            .max_concurrent_uni_streams(0u32.into())
            // Retain at most the newest unsent pointer, never a trail.
            .datagram_send_buffer_size(crate::pipeline::MOVE_BYTES)
            // The receive window also charges the path and Bytes metadata.
            // 96 bytes fits one 25-byte move with that metadata on our 64-bit targets.
            .datagram_receive_buffer_size(Some(96))
            .stream_receive_window((5u32 << 20).into())
            .receive_window((9u32 << 20).into())
            // Bound unacknowledged bytes independently of writer admission.
            // Large sync frames stream incrementally under QUIC flow control.
            .send_window(512 << 10)
            .keep_alive_interval(Duration::from_secs(2));
        // A relay-only path can outlive its failed WebSocket. Bound this like
        // the publisher's existing silence deadline so a stalled transport
        // wakes the armed reconnect logic. Migrating paths can keep the link.
        let transport = if matches!(&policy, Policy::Custom(list) if list.urls().len() > 1) {
            transport.max_idle_timeout(Some(iroh::endpoint::VarInt::from_u32(4_000).into()))
        } else {
            transport
        }
        .build();
        let build = || -> Result<iroh::endpoint::Builder> {
            let mut builder = Endpoint::builder(presets::N0)
                .secret_key(key.0.clone())
                .alpns(protocols.clone())
                // Use QUIC path probing without requesting a gateway port mapping.
                .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)
                .transport_config(transport.clone());
            #[cfg(target_os = "android")]
            {
                builder = builder.dns_resolver(iroh::dns::DnsResolver::custom(android_dns::System));
            }
            builder = match &policy {
                Policy::Auto => builder,
                // No directory publication, relay transport or silent fallback
                // when the owner has explicitly limited this to a direct hint.
                Policy::DirectOnly => builder
                    .relay_mode(RelayMode::Disabled)
                    .net_report_config(iroh::endpoint::NetReportConfig::minimal())
                    .clear_address_lookup(),
                Policy::Custom(urls) => builder
                    .clear_address_lookup()
                    .relay_mode(RelayMode::Custom(urls.map())),
            };
            if let Some(subnet) = local {
                builder = builder
                    .clear_ip_transports()
                    .bind_addr_with_opts(
                        std::net::SocketAddrV4::new(subnet.address, port),
                        iroh::endpoint::BindOpts::default()
                            .set_prefix_len(subnet.prefix)
                            .set_is_default_route(false)
                            .set_is_required(true),
                    )
                    .map_err(|_| Error::Endpoint)?;
            } else if port != 0 {
                builder = builder
                    .clear_ip_transports()
                    .bind_addr(std::net::SocketAddrV4::new(
                        std::net::Ipv4Addr::UNSPECIFIED,
                        port,
                    ))
                    .map_err(|_| Error::Endpoint)?
                    .bind_addr_with_opts(
                        std::net::SocketAddrV6::new(std::net::Ipv6Addr::UNSPECIFIED, port, 0, 0),
                        iroh::endpoint::BindOpts::default().set_is_required(false),
                    )
                    .map_err(|_| Error::Endpoint)?;
            }
            Ok(configure(builder))
        };
        // Stop closes admission immediately. The previous QUIC endpoint can
        // briefly retain the fixed port while it sends the final Stop frame.
        // Never change ports, reuse another listener, or retry trust errors.
        let ep = timeout(Duration::from_secs(10), async {
            let grace = Instant::now() + Duration::from_millis(1200);
            loop {
                match build()?.bind().await {
                    Ok(ep) => return Ok(ep),
                    Err(iroh::endpoint::BindError::Sockets { source, .. })
                        if port != 0
                            && source.kind() == std::io::ErrorKind::AddrInUse
                            && Instant::now() < grace =>
                    {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                    Err(_) => return Err(Error::Transport),
                }
            }
        })
        .await
        .map_err(|_| Error::Timeout)??;
        let node = Arc::new(Self {
            id: ep.id(),
            ep: std::sync::Mutex::new(Some(ep)),
            policy,
            admission: admission::Admission::new(&role, local),
            role,
            invite: OnceLock::new(),
            consumed: AtomicBool::new(false),
            closing: AtomicBool::new(false),
        });
        node.dispatch()?;
        failover::watch(&node);
        Ok(node)
    }
    pub fn id(&self) -> EndpointId {
        self.id
    }
    fn endpoint(&self) -> Result<Endpoint> {
        self.ep
            .lock()
            .map_err(|_| Error::State)?
            .clone()
            .ok_or(Error::Stopped)
    }
    pub async fn notify_network_change(&self) {
        if !self.closing.load(SeqCst) {
            if let Ok(ep) = self.endpoint() {
                ep.network_change().await;
            }
        }
    }
    pub fn stop_admission(&self) {
        self.closing.store(true, SeqCst);
        self.close_routes();
        if self.admission.shared() {
            return;
        }
        if let Ok(ep) = self.endpoint() {
            ep.set_alpns(vec![]);
        }
    }
    pub async fn shutdown(&self) {
        self.stop_admission();
        // iroh retains the UDP socket until the last Endpoint handle drops.
        // A stopped Swift model or wrapper can outlive the next Start.
        let endpoint = self.ep.lock().ok().and_then(|mut e| e.take());
        if let Some(ep) = endpoint.filter(|_| !self.admission.shared()) {
            ep.close().await;
        }
    }
    pub async fn destination(&self) -> Result<Destination> {
        if matches!(self.role, Role::Viewer) || self.closing.load(SeqCst) {
            return Err(Error::State);
        }
        // Prefer an actual private interface. Never put discovered public
        // socket addresses into a QR, a stored pairing or a session report.
        let start = Instant::now();
        loop {
            let addr = self.endpoint()?.addr();
            let lan = addr
                .ip_addrs()
                .copied()
                .filter(|s| {
                    is_lan(s.ip())
                        && self
                            .admission
                            .local_subnet()
                            .is_none_or(|n| s.ip() == std::net::IpAddr::V4(n.address))
                })
                .min_by_key(|s| {
                    (
                        !matches!(s.ip(),std::net::IpAddr::V4(ip) if ip.is_private()),
                        s.is_ipv6(),
                    )
                });
            let relay = match &self.policy {
                Policy::DirectOnly => None,
                Policy::Custom(list) => list.urls().first().cloned(),
                Policy::Auto => addr.relay_urls().next().cloned(),
            };
            if (lan.is_some() && (relay.is_some() || self.policy == Policy::DirectOnly))
                || (relay.is_some()
                    && addr.ip_addrs().next().is_none()
                    && self.policy != Policy::Auto)
                || start.elapsed() >= Duration::from_secs(3)
            {
                if self.policy == Policy::DirectOnly && lan.is_none() {
                    return Err(Error::Endpoint);
                }
                return Ok(Destination {
                    id: self.id(),
                    lan,
                    relays: match &self.policy {
                        Policy::Custom(list) => list.urls().to_vec(),
                        _ => relay.into_iter().collect(),
                    },
                });
            }
            if self.closing.load(SeqCst) {
                return Err(Error::Stopped);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
    pub async fn issue(&self) -> Result<Zeroizing<String>> {
        if !matches!(self.role, Role::Enrollment) || self.invite.get().is_some() {
            return Err(Error::State);
        }
        let offer = Invite::issue(self.destination().await?)?;
        let code = offer.code();
        self.invite.set(offer).map_err(|_| Error::State)?;
        Ok(code)
    }
    fn remote(&self, target: &Destination) -> Result<EndpointAddr> {
        if !matches!(self.role, Role::Viewer) || target.id == self.id() || self.closing.load(SeqCst)
        {
            return Err(Error::Trust);
        }
        let mut remote = EndpointAddr::new(target.id);
        if let Some(lan) = target.lan {
            remote = remote.with_ip_addr(lan);
        }
        match &self.policy {
            Policy::Auto => {
                if let Some(url) = target.relays.first() {
                    // A scanned URL can never pick an arbitrary rendezvous service.
                    if iroh::endpoint::default_relay_mode()
                        .relay_map()
                        .contains(url)
                    {
                        remote = remote.with_relay_url(url.clone());
                    }
                }
            }
            Policy::Custom(list) => {
                for url in list.urls() {
                    remote = remote.with_relay_url(url.clone());
                }
            }
            Policy::DirectOnly if target.lan.is_none() => return Err(Error::Endpoint),
            Policy::DirectOnly => {}
        }
        Ok(remote)
    }
    async fn outgoing(&self, target: &Destination, alpn: &[u8]) -> Result<Connection> {
        let addr = self.remote(target)?;
        let c = timeout(
            Duration::from_secs(14),
            self.endpoint()?.connect(addr, alpn),
        )
        .await
        .map_err(|_| Error::Timeout)?
        .map_err(|_| Error::Transport)?;
        if c.alpn() != alpn || c.remote_id() != target.id || self.closing.load(SeqCst) {
            reject(&c);
            return Err(Error::Trust);
        }
        Ok(c)
    }
    async fn incoming(&self, protocol: &[u8]) -> Result<Connection> {
        if self.admission.shared() || matches!(self.role, Role::Host(_)) {
            return self.routed().await;
        }
        loop {
            if self.closing.load(SeqCst) {
                return Err(Error::Stopped);
            }
            let next = self.endpoint()?.accept().await.ok_or(Error::Stopped)?;
            let Ok(Ok(c)) = timeout(Duration::from_secs(5), next).await else {
                continue;
            };
            if self.closing.load(SeqCst)
                || c.alpn() != protocol
                || c.remote_id() == self.id()
                || !self.admission.permits_path(&c)
            {
                reject(&c);
                continue;
            }
            return Ok(c);
        }
    }
    /// The only unknown-ID stream allowed by an enrollment endpoint is
    /// exactly one fixed-sized proof. No producer, media or input exists here.
    pub async fn request(&self) -> Result<Request> {
        let ticket = self.invite.get().ok_or(Error::State)?;
        ticket.current()?;
        if self.consumed.load(SeqCst) {
            return Err(Error::Expired);
        }
        let left = ticket.expires().saturating_sub(unix_time()?);
        timeout(Duration::from_secs(left), async {
            loop {
                let c = self.incoming(PAIR_ALPN).await?;
                let remote = c.remote_id();
                let checked = timeout(Duration::from_secs(4), async {
                    let (tx, mut rx) = c.accept_bi().await.map_err(|_| Error::Transport)?;
                    let mut proof = Zeroizing::new([0; 32]);
                    rx.read_exact(&mut *proof)
                        .await
                        .map_err(|_| Error::Transport)?;
                    ticket
                        .proof(remote)?
                        .verify_slice(&*proof)
                        .map_err(|_| Error::Trust)?;
                    Ok::<_, Error>((tx, rx))
                })
                .await;
                let Ok(Ok((tx, rx))) = checked else {
                    reject(&c);
                    continue;
                };
                if !self.admission.permits_path(&c) {
                    reject(&c);
                    continue;
                }
                if self.consumed.swap(true, SeqCst) || self.closing.load(SeqCst) {
                    reject(&c);
                    return Err(Error::Expired);
                }
                // This is the pairing connection only. The fixed proof and
                // receipt stream remain byte-compatible with legacy viewers.
                // Never wait on (or accept) a hint before the proof succeeds.
                let kind = match timeout(Duration::from_millis(45), c.read_datagram()).await {
                    Ok(Ok(data)) if data.len() == 3 && data[..2] == *b"NV" => {
                        ViewerKind::from_tag(data[2])
                    }
                    _ => ViewerKind::from_tag(0),
                };
                if self.closing.load(SeqCst) {
                    reject(&c);
                    return Err(Error::Stopped);
                }
                return Ok(Request {
                    local: self.admission.local_subnet(),
                    kind,
                    peer: Destination::pin_only(remote),
                    expires: ticket.expires(),
                    c,
                    tx,
                    rx,
                });
            }
        })
        .await
        .map_err(|_| Error::Expired)?
    }
    pub async fn enroll(&self, ticket: &Invite, confirmed: Pin) -> Result<Destination> {
        self.enroll_device(ticket, confirmed, ViewerKind::from_tag(0))
            .await
    }
    pub async fn enroll_device(
        &self,
        ticket: &Invite,
        confirmed: Pin,
        kind: ViewerKind,
    ) -> Result<Destination> {
        if confirmed != ticket.target().fingerprint() {
            return Err(Error::Trust);
        }
        ticket.current()?;
        let c = self.outgoing(ticket.target(), PAIR_ALPN).await?;
        // An optional, unreliable suggestion. Losing it simply leaves the
        // owner’s device picker at its generic value. Never send a device name.
        if kind.tag() != 0 {
            let _ = c.send_datagram(vec![b'N', b'V', kind.tag()].into());
        }
        let left = ticket.expires().saturating_sub(unix_time()?);
        timeout(Duration::from_secs(left), async {
            let (mut tx, mut rx) = c.open_bi().await.map_err(|_| Error::Transport)?;
            let mut proof = ticket.proof(self.id())?.finalize().into_bytes();
            let sent = tx.write_all(&proof).await;
            proof.fill(0);
            sent.map_err(|_| Error::Transport)?;
            let mut status = [0u8];
            rx.read_exact(&mut status).await.map_err(|_| Error::Trust)?;
            ticket.current()?;
            if status != [1] || self.closing.load(SeqCst) {
                return Err(Error::Trust);
            }
            tx.write_all(&[2]).await.map_err(|_| Error::Transport)?;
            let mut done = [0u8];
            rx.read_exact(&mut done)
                .await
                .map_err(|_| Error::Transport)?;
            if done != [3] || self.closing.load(SeqCst) {
                return Err(Error::Trust);
            }
            ticket.current()?;
            Ok(ticket.target().clone())
        })
        .await
        .map_err(|_| Error::Expired)?
    }
    pub async fn accept(self: &Arc<Self>) -> Result<Arc<Pipes>> {
        let Role::Host(_) = &self.role else {
            return Err(Error::State);
        };
        loop {
            let c = self.incoming(SESSION_ALPN).await?;
            // Both IDs come from completed authenticated handshakes. Do not
            // accept a stream or launch a publisher for an unknown endpoint.
            if !self.admission.permits(&c) {
                reject(&c);
                continue;
            }
            match timeout(
                Duration::from_secs(5),
                Pipes::open(self.clone(), c.clone(), true),
            )
            .await
            {
                Ok(Ok(io)) if !self.closing.load(SeqCst) && self.admission.permits(&c) => {
                    return Ok(io)
                }
                _ => reject(&c),
            }
        }
    }
    pub async fn dial(self: &Arc<Self>, target: &Destination) -> Result<Arc<Pipes>> {
        let c = self.outgoing(target, SESSION_ALPN).await?;
        timeout(Duration::from_secs(5), Pipes::open(self.clone(), c, false))
            .await
            .map_err(|_| Error::Timeout)?
    }
}
fn reject(c: &Connection) {
    c.close(1u32.into(), b"")
}

pub struct Request {
    local: Option<admission::LocalSubnet>,
    kind: ViewerKind,
    peer: Destination,
    expires: u64,
    c: Connection,
    tx: SendStream,
    rx: RecvStream,
}
impl Request {
    pub fn viewer_kind(&self) -> ViewerKind {
        self.kind
    }
    pub fn peer(&self) -> &Destination {
        &self.peer
    }
    pub fn current(&self) -> bool {
        self.c.close_reason().is_none()
            && self.local.is_none_or(|network| network.permits(&self.c))
            && unix_time().is_ok_and(|now| now < self.expires)
    }
    /// Called only after the operator compares the authenticated fingerprint
    /// and approves this candidate. Persist trust only on mutual confirmation.
    pub async fn approve(mut self) -> Result<()> {
        if !self.current() {
            return Err(Error::Expired);
        }
        timeout(Duration::from_secs(5), async {
            self.tx
                .write_all(&[1])
                .await
                .map_err(|_| Error::Transport)?;
            let mut ack = [0];
            self.rx
                .read_exact(&mut ack)
                .await
                .map_err(|_| Error::Transport)?;
            if ack != [2] || !self.current() {
                return Err(Error::Trust);
            }
            self.tx
                .write_all(&[3])
                .await
                .map_err(|_| Error::Transport)?;
            self.tx.finish().map_err(|_| Error::Transport)?;
            let _ = self.tx.stopped().await;
            Ok(())
        })
        .await
        .map_err(|_| Error::Timeout)?
    }
    pub fn deny(self) {
        reject(&self.c)
    }
}

#[cfg(test)]
#[test]
fn lan_and_direct_labels_come_from_the_selected_address_not_delay() {
    use std::net::{Ipv4Addr, Ipv6Addr};
    assert!(is_lan(Ipv4Addr::new(192, 168, 10, 3).into()));
    assert!(is_lan(Ipv6Addr::new(0xfdab, 2, 3, 4, 0, 0, 0, 9).into()));
    assert!(!is_lan(Ipv4Addr::new(192, 0, 2, 1).into()));
    assert!(!is_lan(Ipv4Addr::new(100, 64, 0, 1).into()));
    assert!(!is_lan(
        Ipv6Addr::new(0x2001, 0xdb8, 3, 4, 0, 0, 0, 9).into()
    ));
    assert!(!is_lan(
        Ipv6Addr::new(0xfd7a, 0x115c, 0xa1e0, 4, 0, 0, 0, 9).into()
    ));
}
