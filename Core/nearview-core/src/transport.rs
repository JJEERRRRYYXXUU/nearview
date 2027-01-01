//! A single pinned leaf is the only trust anchor. The identity on the wire
//! is the certificate fingerprint rather than a DNS name. Swift generates
//! a self-signed P-256 certificate without a DNS subject alternative name.
use crate::{
    network::Binding,
    pairing::{canonical, overlay, unix_time, Invitation, Pin, ViewerKind},
    wire::{Channel, Header, Packet, Reader, Revision, Sender, HEADER, MAX_READ},
    Error, Result,
};
use quinn::{
    crypto::rustls::{HandshakeData, QuicClientConfig},
    ClientConfig, Connection, Endpoint, RecvStream, SendStream, TransportConfig, VarInt,
};
use rcgen::{
    CertificateParams, DistinguishedName, DnType, ExtendedKeyUsagePurpose, KeyPair, KeyUsagePurpose,
};
use rustls::{
    client::{
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
        verify_server_cert_signed_by_trust_anchor, Resumption,
    },
    crypto::{verify_tls13_signature, CryptoProvider},
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime},
    server::ParsedCertificate,
    DigitallySignedStruct, RootCertStore, SignatureScheme,
};
use std::{
    net::{SocketAddr, UdpSocket},
    sync::Arc,
    time::Duration,
};
use time::OffsetDateTime;
use tokio::time::timeout;
use zeroize::Zeroizing;

const ENROLL: &[u8] = b"nearview/pair/1";
const ENROLL_DEVICE: &[u8] = b"nearview/pair/1/device";

// Quinn's rustls-ring feature and the P-256 identity issuer share this
// provider. Keep the exception local and visible until the Android toolchain
// also supports a tested hybrid key exchange provider.
pub(crate) fn default_provider() -> CryptoProvider {
    #[expect(deprecated, reason = "ring does not offer post-quantum key exchange")]
    rustls::crypto::ring::default_provider()
}

/// The caller seals this record with the platform's protected storage.
/// It is never part of a packet, trace, macro, backup export or debug string.
pub struct Identity {
    cert: CertificateDer<'static>,
    key: Zeroizing<Vec<u8>>,
}
impl Identity {
    pub fn generate() -> Result<Self> {
        let pair =
            KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256).map_err(|_| Error::Trust)?;
        let now = OffsetDateTime::now_utc();
        let mut params = CertificateParams::new(Vec::<String>::new()).map_err(|_| Error::Trust)?;
        params.distinguished_name = DistinguishedName::new();
        params
            .distinguished_name
            .push(DnType::CommonName, "Nearview");
        params.not_before = now - time::Duration::minutes(10);
        params.not_after = now + time::Duration::days(365);
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        params.extended_key_usages = vec![
            ExtendedKeyUsagePurpose::ClientAuth,
            ExtendedKeyUsagePurpose::ServerAuth,
        ];
        let cert = params.self_signed(&pair).map_err(|_| Error::Trust)?;
        Ok(Self {
            cert: cert.der().clone(),
            key: Zeroizing::new(pair.serialize_der()),
        })
    }
    fn private_key(&self) -> PrivateKeyDer<'static> {
        PrivatePkcs8KeyDer::from(self.key.to_vec()).into()
    }
    pub fn pin(&self) -> Pin {
        Pin::certificate(self.cert.as_ref())
    }
    pub fn record(&self) -> Zeroizing<Vec<u8>> {
        let mut bytes = Zeroizing::new(Vec::with_capacity(5 + self.cert.len() + self.key.len()));
        bytes.push(1);
        for value in [self.cert.as_ref(), self.key.as_slice()] {
            bytes.extend_from_slice(&(value.len() as u16).to_be_bytes());
            bytes.extend_from_slice(value);
        }
        bytes
    }
    pub fn restore(bytes: &[u8]) -> Result<Self> {
        if bytes.len() > 8192 {
            return Err(Error::Trust);
        }
        let mut r = Reader(bytes);
        if r.u8()? != 1 {
            return Err(Error::Trust);
        }
        let n = r.u16()?;
        let cert = CertificateDer::from(r.take(n as usize)?.to_vec());
        let n = r.u16()?;
        let key = Zeroizing::new(r.take(n as usize)?.to_vec());
        r.finish()?;
        let result = Self { cert, key };
        check_leaf(result.pin(), &result.cert, UnixTime::now()).map_err(|_| Error::Trust)?;
        let key = rustls::sign::CertifiedKey::from_der(
            vec![result.cert.clone()],
            result.private_key(),
            &default_provider(),
        )
        .map_err(|_| Error::Trust)?;
        key.keys_match().map_err(|_| Error::Trust)?;
        Ok(result)
    }
}

fn check_leaf(
    expected: Pin,
    cert: &CertificateDer<'_>,
    now: UnixTime,
) -> std::result::Result<(), rustls::Error> {
    if !expected.matches(cert.as_ref()) {
        return Err(rustls::Error::InvalidCertificate(
            rustls::CertificateError::UnknownIssuer,
        ));
    }
    let mut roots = RootCertStore::empty();
    roots.add(cert.clone())?;
    let parsed = ParsedCertificate::try_from(cert)?;
    verify_server_cert_signed_by_trust_anchor(
        &parsed,
        &roots,
        &[],
        now,
        default_provider().signature_verification_algorithms.all,
    )
}
#[derive(Debug)]
struct Pinned(Pin);
impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        cert: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _name: &ServerName<'_>,
        _ocsp: &[u8],
        now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        if !intermediates.is_empty() {
            return Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::UnknownIssuer,
            ));
        }
        check_leaf(self.0, cert, now)?;
        Ok(ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("TLS 1.3 required".into()))
    }
    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &default_provider().signature_verification_algorithms,
        )
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }
}

fn configuration(
    id: &Identity,
    peer: Pin,
    protocols: &[&[u8]],
    overlay: bool,
) -> Result<ClientConfig> {
    if id.pin() == peer {
        return Err(Error::Trust);
    }
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(default_provider()))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|_| Error::Trust)?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(Pinned(peer)))
        .with_client_auth_cert(vec![id.cert.clone()], id.private_key())
        .map_err(|_| Error::Trust)?;
    tls.alpn_protocols = protocols.iter().map(|v| v.to_vec()).collect();
    tls.enable_sni = false;
    tls.resumption = Resumption::disabled();
    tls.enable_early_data = false;
    let crypto = QuicClientConfig::try_from(tls).map_err(|_| Error::Trust)?;
    let mut config = ClientConfig::new(Arc::new(crypto));
    let mut transport = TransportConfig::default();
    let seconds = if protocols.contains(&ENROLL) { 120 } else { 6 };
    transport
        .max_concurrent_bidi_streams(VarInt::from_u32(0))
        .max_concurrent_uni_streams(VarInt::from_u32(0))
        .keep_alive_interval(Some(Duration::from_secs(2)))
        .max_idle_timeout(Some(
            Duration::from_secs(seconds)
                .try_into()
                .map_err(|_| Error::State)?,
        ))
        .datagram_receive_buffer_size(None);
    if overlay {
        transport
            .initial_mtu(1200)
            .min_mtu(1200)
            .mtu_discovery_config(None);
    }
    config.transport_config(Arc::new(transport));
    Ok(config)
}

/// A hostname is only a hint. Choose a permitted numeric answer and bind the
/// concrete source IP selected by the OS for that answer. Do not redial on
/// another answer or policy after any authentication failure.
#[derive(Clone, Copy, Eq, PartialEq)]
pub(crate) struct Route {
    binding: Binding,
    pub(crate) peer: SocketAddr,
    pub(crate) overlay: bool,
}
impl Route {
    pub(crate) async fn resolve(address: &str, port: u16) -> Result<Self> {
        if port == 0 {
            return Err(Error::Endpoint);
        }
        let name = canonical(address)?;
        let answers = timeout(
            Duration::from_secs(4),
            tokio::net::lookup_host((name.as_str(), port)),
        )
        .await
        .map_err(|_| Error::Timeout)?
        .map_err(|_| Error::Endpoint)?;
        for peer in answers {
            if let Ok(binding) = Binding::for_peer(peer) {
                return Ok(Self {
                    binding,
                    peer,
                    overlay: binding.tunnel
                        || overlay(address)
                        || overlay(&peer.ip().to_string())
                        || overlay(&binding.local.to_string()),
                });
            }
        }
        Err(Error::Endpoint)
    }

    pub(crate) fn endpoints(self, conn: &Connection) -> Result<()> {
        if conn.remote_address() != self.peer
            || conn.local_ip().is_some_and(|ip| ip != self.binding.local)
        {
            return Err(Error::Endpoint);
        }
        Ok(())
    }

    pub(crate) fn check(self, conn: &Connection) -> Result<()> {
        self.endpoints(conn)?;
        #[cfg(test)]
        if self.peer.ip().is_loopback() && self.binding.local == self.peer.ip() {
            return Ok(());
        }
        if Binding::for_peer(self.peer)? != self.binding {
            return Err(Error::Endpoint);
        }
        Ok(())
    }
    #[cfg(test)]
    pub(crate) fn loopback(port: u16, overlay: bool) -> Self {
        let peer = SocketAddr::from(([127, 0, 0, 1], port));
        Self {
            peer,
            binding: Binding::loopback(peer.ip()),
            overlay,
        }
    }
}

pub(crate) struct Stream {
    pub(crate) endpoint: Endpoint,
    pub(crate) conn: Connection,
    pub(crate) tx: SendStream,
    pub(crate) rx: RecvStream,
    pub(crate) protocol: Vec<u8>,
}
impl Stream {
    async fn open(route: Route, id: &Identity, pin: Pin, protocols: &[&[u8]]) -> Result<Self> {
        let config = configuration(id, pin, protocols, route.overlay)?;
        let socket = UdpSocket::bind(SocketAddr::new(route.binding.local, 0))
            .map_err(|_| Error::Endpoint)?;
        let mut endpoint_cfg = quinn::EndpointConfig::default();
        if route.overlay {
            endpoint_cfg
                .max_udp_payload_size(1200)
                .map_err(|_| Error::State)?;
        }
        let endpoint = Endpoint::new(endpoint_cfg, None, socket, Arc::new(quinn::TokioRuntime))
            .map_err(|_| Error::Transport)?;
        let connecting = endpoint
            .connect_with(config, route.peer, "nearview.invalid")
            .map_err(|_| Error::Endpoint)?;
        // No early data. A rejected certificate or unsupported TLS/ALPN is terminal.
        let conn = timeout(Duration::from_secs(6), connecting)
            .await
            .map_err(|_| Error::Timeout)?
            .map_err(|error| match error {
                quinn::ConnectionError::TimedOut => Error::Timeout,
                quinn::ConnectionError::Reset => Error::Transport,
                _ => Error::Trust,
            })?;
        route.check(&conn)?;
        let protocol = conn
            .handshake_data()
            .and_then(|v| v.downcast::<HandshakeData>().ok())
            .and_then(|data| data.protocol)
            .ok_or(Error::Unsupported)?;
        let chain = conn
            .peer_identity()
            .and_then(|v| v.downcast::<Vec<CertificateDer<'static>>>().ok())
            .ok_or(Error::Trust)?;
        if chain.len() != 1 || !pin.matches(&chain[0]) || !protocols.contains(&protocol.as_slice())
        {
            return Err(Error::Trust);
        }
        let (tx, rx) = timeout(Duration::from_secs(4), conn.open_bi())
            .await
            .map_err(|_| Error::Timeout)?
            .map_err(|_| Error::Transport)?;
        if tx.id().index() != 0 || rx.id() != tx.id() {
            return Err(Error::State);
        }
        Ok(Self {
            endpoint,
            conn,
            tx,
            rx,
            protocol,
        })
    }
    pub(crate) async fn session(
        route: Route,
        id: &Identity,
        peer: Pin,
        versions: &[Revision],
    ) -> Result<Self> {
        let protocols = versions.iter().map(|v| v.alpn()).collect::<Vec<_>>();
        Self::open(route, id, peer, &protocols).await
    }
}

pub(crate) async fn write(tx: &mut SendStream, packet: &Packet) -> Result<()> {
    let bytes = packet.encode()?;
    timeout(Duration::from_secs(2), tx.write_all(&bytes))
        .await
        .map_err(|_| Error::Timeout)?
        .map_err(|_| Error::Transport)
}
/// Network.framework can deliver a clean FIN on the feedback channel
/// before the optional endSharing packet arrives. End the foreground intent
/// on an orderly peer close. Only a local suspension can retain it across a
/// deliberate disconnect. A partial header or body is always invalid.
fn header_failure(error: quinn::ReadExactError) -> Error {
    match error {
        quinn::ReadExactError::FinishedEarly(0) => Error::Stopped,
        quinn::ReadExactError::FinishedEarly(_) => Error::Malformed,
        quinn::ReadExactError::ReadError(_) => Error::Transport,
    }
}

#[test]
fn orderly_fin_ends_intent_and_partial_headers_are_invalid() {
    use quinn::ReadExactError::{FinishedEarly, ReadError};
    assert_eq!(header_failure(FinishedEarly(0)), Error::Stopped);
    for n in 1..HEADER {
        assert_eq!(header_failure(FinishedEarly(n)), Error::Malformed);
    }
    assert_eq!(
        header_failure(ReadError(quinn::ReadError::Reset(1u32.into()))),
        Error::Transport
    );
}

pub(crate) async fn read(
    rx: &mut RecvStream,
    channel: Channel,
    feedback: bool,
    session: u64,
) -> Result<Packet> {
    let mut bytes = [0; HEADER];
    rx.read_exact(&mut bytes).await.map_err(header_failure)?;
    let h = Header::parse(&bytes)?;
    h.validate_route(Sender::Host, channel, feedback, session)?;
    let mut body = vec![0; h.length];
    for chunk in body.chunks_mut(MAX_READ) {
        rx.read_exact(chunk).await.map_err(|e| match e {
            quinn::ReadExactError::FinishedEarly(_) => Error::Malformed,
            _ => Error::Transport,
        })?;
    }
    Packet::new(h.kind, h.session, h.id, body)
}

pub async fn enroll(id: &Identity, offer: &Invitation) -> Result<(String, Pin)> {
    if !offer.valid_at(unix_time()?) {
        return Err(Error::Expired);
    }
    for candidate in offer.addresses() {
        if let Ok(route) = Route::resolve(candidate, offer.port()).await {
            enroll_route(id, offer, route).await?;
            return Ok((candidate.clone(), offer.host()));
        }
    }
    Err(Error::Endpoint)
}

pub(crate) async fn enroll_route(id: &Identity, offer: &Invitation, route: Route) -> Result<()> {
    enroll_device(id, offer, route, ViewerKind::from_tag(0)).await
}
async fn enroll_device(
    id: &Identity,
    offer: &Invitation,
    route: Route,
    kind: ViewerKind,
) -> Result<()> {
    let now = unix_time()?;
    if !offer.valid_at(now) || id.pin() == offer.host() {
        return Err(Error::Expired);
    }
    let deadline = Duration::from_secs(offer.expires() - now);
    timeout(deadline, async {
        let protocols: &[&[u8]] = if kind.tag() == 0 {
            &[ENROLL]
        } else {
            &[ENROLL_DEVICE, ENROLL]
        };
        let mut connection = Stream::open(route, id, offer.host(), protocols).await?;
        let proof = offer.proof(id.pin(), unix_time()?)?;
        connection
            .tx
            .write_all(&*proof)
            .await
            .map_err(|_| Error::Transport)?;
        if connection.protocol == ENROLL_DEVICE {
            connection
                .tx
                .write_all(&[kind.tag()])
                .await
                .map_err(|_| Error::Transport)?;
        }
        let mut approval = [0];
        connection
            .rx
            .read_exact(&mut approval)
            .await
            .map_err(|_| Error::Trust)?;
        if approval != [1] || !offer.valid_at(unix_time()?) {
            return Err(Error::Trust);
        }
        route.check(&connection.conn)?;
        connection
            .tx
            .write_all(&[2])
            .await
            .map_err(|_| Error::Transport)?;
        // Retain the connection until the host consumes the receipt and closes.
        match connection.rx.read(&mut approval).await {
            Ok(None)
            | Err(quinn::ReadError::ConnectionLost(
                quinn::ConnectionError::ApplicationClosed(_)
                | quinn::ConnectionError::ConnectionClosed(_),
            ))
            | Err(quinn::ReadError::Reset(_)) => Ok(()),
            Ok(Some(_)) => Err(Error::Malformed),
            _ => Err(Error::Transport),
        }
    })
    .await
    .map_err(|_| Error::Expired)?
}

/// A review is consumed once, including rejection or cancellation. No worker
/// can finish enrollment after the platform has invalidated its review screen.
pub struct Review {
    offer: Invitation,
    started: std::sync::atomic::AtomicBool,
    cancel: tokio::sync::watch::Sender<bool>,
}
impl Review {
    pub fn parse(code: &str) -> Result<Self> {
        Ok(Self {
            offer: Invitation::parse(code, unix_time()?)?,
            started: std::sync::atomic::AtomicBool::new(false),
            cancel: tokio::sync::watch::channel(false).0,
        })
    }
    pub fn offer(&self) -> &Invitation {
        &self.offer
    }
    pub fn cancel(&self) {
        self.cancel.send_replace(true);
    }
    pub fn approve(&self, id: &Identity, address: &str, confirmed: Pin) -> Result<Pin> {
        self.approve_device(id, address, confirmed, ViewerKind::from_tag(0))
    }
    pub fn approve_device(
        &self,
        id: &Identity,
        address: &str,
        confirmed: Pin,
        kind: ViewerKind,
    ) -> Result<Pin> {
        if self.started.swap(true, std::sync::atomic::Ordering::SeqCst)
            || !self.offer.addresses().iter().any(|a| a == address)
            || confirmed != self.offer.host()
            || *self.cancel.borrow()
        {
            return Err(Error::Trust);
        }
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| Error::Transport)?;
        let mut cancelled = self.cancel.subscribe();
        if *cancelled.borrow_and_update() {
            return Err(Error::Stopped);
        }
        let outcome = runtime.block_on(async {
            tokio::select! {
                biased;
                _=cancelled.changed()=>Err(Error::Stopped),
                result=async{
                    let route=Route::resolve(address,self.offer.port()).await?;
                    enroll_device(id,&self.offer,route,kind).await
                }=>result
            }
        });
        runtime.shutdown_background();
        outcome?;
        if *self.cancel.borrow() {
            return Err(Error::Stopped);
        }
        Ok(self.offer.host())
    }
}
