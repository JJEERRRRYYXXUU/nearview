//! A publishable identifier is not authority. The invitation secret is valid
//! for one approval only. Saved destinations never contain the secret.
use super::*;
use crate::pairing::{unix_time, HostPlatform, Pin, LIFETIME};
use crate::wire::Reader;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::net::SocketAddr;
use zeroize::Zeroizing;

pub const PREFIX: &str = "nearview://pair/3/";
pub const SAVED: &str = "nv3.";
// A host must be able to reopen the exact port in a saved invitation.
// Keep the Windows listener below the default Windows dynamic range.
// This is fixed at build time. No ephemeral, wildcard or relay fallback.
pub const PORT: u16 = if cfg!(windows) { 48515 } else { 49515 };
const RELAY_MAX: usize = 240;
pub const MULTI_PREFIX: &str = "nearview://pair/4/";
const MULTI_SAVED: &str = "nv4.";
const MAX_RELAYS: usize = 8;
// Leaves room for the longest LAN hint, identity, token and expiry in
// the existing 1024-byte QR rendering budget.
const MAX_LIST_BYTES: usize = 600;

#[derive(Clone, PartialEq, Eq)]
pub struct RelayList(Vec<RelayUrl>);
impl RelayList {
    pub fn parse<'a>(origins: impl IntoIterator<Item = &'a str>) -> Result<Self> {
        let mut urls = Vec::new();
        let mut bytes = 0;
        for value in origins {
            if urls.len() >= MAX_RELAYS {
                return Err(Error::Endpoint);
            }
            let url = parse_relay(value)?;
            bytes += url.to_string().len() + 1;
            if bytes > MAX_LIST_BYTES || urls.contains(&url) {
                return Err(Error::Endpoint);
            }
            urls.push(url);
        }
        if urls.is_empty() {
            return Err(Error::Endpoint);
        }
        Ok(Self(urls))
    }
    pub fn urls(&self) -> &[RelayUrl] {
        &self.0
    }
    pub(super) fn map(&self) -> RelayMap {
        self.0
            .iter()
            .cloned()
            .map(|url| {
                let mut config = iroh::RelayConfig::from(url);
                if let Some(quic) = config.quic.as_mut() {
                    quic.port = 3478;
                }
                config
            })
            .collect()
    }
}

#[derive(Clone, PartialEq, Eq)]
pub enum Policy {
    Auto,
    DirectOnly,
    Custom(RelayList),
}
impl Policy {
    pub fn parse(value: &str) -> Result<Self> {
        match value {
            "auto" => Ok(Self::Auto),
            "direct_only" => Ok(Self::DirectOnly),
            other => Ok(Self::Custom(RelayList::parse(other.split('\n'))?)),
        }
    }
}

fn parse_relay(value: &str) -> Result<RelayUrl> {
    let authority = value
        .strip_prefix("https://")
        .ok_or(Error::Endpoint)?
        .strip_suffix('/')
        .unwrap_or(&value[8..]);
    if value.len() > RELAY_MAX
        || !value.is_ascii()
        || value.bytes().any(|b| b <= 32 || b == 127)
        || authority.contains(['/', '\\', '@', '?', '#', '%'])
    {
        return Err(Error::Endpoint);
    }
    let url = url::Url::parse(value).map_err(|_| Error::Endpoint)?;
    if url.host().is_none()
        || url.port() == Some(0)
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(Error::Endpoint);
    }
    let relay = value.parse::<RelayUrl>().map_err(|_| Error::Endpoint)?;
    if relay.to_string().len() > RELAY_MAX {
        return Err(Error::Endpoint);
    }
    Ok(relay)
}

#[derive(Clone, PartialEq, Eq)]
pub struct Destination {
    pub(super) id: EndpointId,
    pub(super) lan: Option<SocketAddr>,
    pub(super) relays: Vec<RelayUrl>,
}
impl Destination {
    pub fn id(&self) -> EndpointId {
        self.id
    }
    pub fn fingerprint(&self) -> Pin {
        Pin::certificate(self.id.as_bytes())
    }
    pub fn has_lan(&self) -> bool {
        self.lan.is_some()
    }
    pub fn has_relay(&self) -> bool {
        !self.relays.is_empty()
    }
    // Single custom origins in existing v3 invitations are also reviewed
    // locally. Never contact them until the viewer confirms the pairing.
    pub fn custom_relays(&self) -> Vec<String> {
        if self.relays.len() == 1
            && iroh::endpoint::default_relay_mode()
                .relay_map()
                .contains(&self.relays[0])
        {
            return vec![];
        }
        self.relays.iter().map(ToString::to_string).collect()
    }
    /// Construct a route-free identity record from an authenticated peer ID.
    /// This does not admit a viewer or establish a network connection.
    pub fn pin_only(id: EndpointId) -> Self {
        Self {
            id,
            lan: None,
            relays: Vec::new(),
        }
    }
    pub fn saved(&self) -> String {
        let prefix = if self.relays.len() > 1 {
            MULTI_SAVED
        } else {
            SAVED
        };
        format!("{prefix}{}", B64.encode(self.bytes()))
    }
    pub fn restore(value: &str) -> Result<Self> {
        if value.len() > 1024 {
            return Err(Error::Malformed);
        }
        let data = B64
            .decode(
                value
                    .strip_prefix(SAVED)
                    .or_else(|| value.strip_prefix(MULTI_SAVED))
                    .ok_or(Error::Malformed)?,
            )
            .map_err(|_| Error::Malformed)?;
        let mut r = Reader(&data);
        let result = Self::read(&mut r, value.starts_with(MULTI_SAVED))?;
        r.finish()?;
        if result.saved() != value {
            return Err(Error::Malformed);
        }
        Ok(result)
    }
    fn bytes(&self) -> Vec<u8> {
        let mut data = self.id.as_bytes().to_vec();
        let lan = self.lan.map(|s| s.to_string()).unwrap_or_default();
        data.push(lan.len() as u8);
        data.extend_from_slice(lan.as_bytes());
        if self.relays.len() > 1 {
            data.push(self.relays.len() as u8);
        }
        if self.relays.is_empty() {
            data.push(0);
        }
        for relay in &self.relays {
            let hint = relay.to_string();
            data.push(hint.len() as u8);
            data.extend_from_slice(hint.as_bytes());
        }
        data
    }
    fn read(reader: &mut Reader<'_>, multi: bool) -> Result<Self> {
        let key = reader.array()?;
        if key == [0; 32] {
            return Err(Error::Trust);
        }
        let id = EndpointId::from_bytes(&key).map_err(|_| Error::Trust)?;
        let mut field = |max| -> Result<&str> {
            let n = reader.u8()? as usize;
            if n > max {
                return Err(Error::Malformed);
            }
            std::str::from_utf8(reader.take(n)?).map_err(|_| Error::Malformed)
        };
        let lan = match field(54)? {
            "" => None,
            value => {
                if value.contains('%') {
                    return Err(Error::Endpoint);
                }
                let addr = value.parse::<SocketAddr>().map_err(|_| Error::Endpoint)?;
                if !is_lan(addr.ip()) || addr.port() == 0 {
                    return Err(Error::Endpoint);
                }
                Some(addr)
            }
        };
        let relays = if multi {
            let count = usize::from(reader.u8()?);
            if !(2..=MAX_RELAYS).contains(&count) {
                return Err(Error::Malformed);
            }
            let mut hints = Vec::with_capacity(count);
            for _ in 0..count {
                let len = reader.u8()? as usize;
                hints.push(std::str::from_utf8(reader.take(len)?).map_err(|_| Error::Malformed)?);
            }
            RelayList::parse(hints)?.0
        } else {
            match field(RELAY_MAX)? {
                "" => vec![],
                hint => vec![parse_relay(hint)?],
            }
        };
        Ok(Self { id, lan, relays })
    }
}

pub struct Invite {
    pub host_platform: Option<HostPlatform>,
    target: Destination,
    expires: u64,
    token: Zeroizing<[u8; 24]>,
}

impl Invite {
    pub fn target(&self) -> &Destination {
        &self.target
    }
    pub fn expires(&self) -> u64 {
        self.expires
    }
    pub(super) fn issue(target: Destination) -> Result<Self> {
        let mut token = Zeroizing::new([0; 24]);
        getrandom::fill(&mut *token).map_err(|_| Error::Trust)?;
        Ok(Self {
            host_platform: None,
            target,
            expires: unix_time()?.checked_add(LIFETIME).ok_or(Error::Expired)?,
            token,
        })
    }
    pub fn parse_at(code: &str, now: u64) -> Result<Self> {
        if code.len() > 1024 {
            return Err(Error::Malformed);
        }
        let (payload, host_platform) = HostPlatform::split(code)?;
        let data = Zeroizing::new(
            B64.decode(
                payload
                    .strip_prefix(PREFIX)
                    .or_else(|| payload.strip_prefix(MULTI_PREFIX))
                    .ok_or(Error::Malformed)?,
            )
            .map_err(|_| Error::Malformed)?,
        );
        let mut reader = Reader(&data);
        let multi = code.starts_with(MULTI_PREFIX);
        if reader.take(4)? != if multi { b"NVP4" } else { b"NVP3" } {
            return Err(Error::Unsupported);
        }
        let target = Destination::read(&mut reader, multi)?;
        let expires = reader.u64()?;
        let token = Zeroizing::new(reader.array()?);
        reader.finish()?;
        let result = Self {
            host_platform,
            target,
            expires,
            token,
        };
        if *result.token == [0; 24] || result.code().as_str() != code {
            return Err(Error::Malformed);
        }
        result.check_at(now)?;
        Ok(result)
    }
    pub fn parse(code: &str) -> Result<Self> {
        Self::parse_at(code, unix_time()?)
    }
    pub fn code(&self) -> Zeroizing<String> {
        let multi = self.target.relays.len() > 1;
        let mut bytes = Zeroizing::new(Vec::from(if multi { *b"NVP4" } else { *b"NVP3" }));
        bytes.extend(self.target.bytes());
        bytes.extend(self.expires.to_be_bytes());
        bytes.extend_from_slice(&*self.token);
        let mut s = Zeroizing::new(String::from(if multi { MULTI_PREFIX } else { PREFIX }));
        B64.encode_string(&*bytes, &mut s);
        if let Some(platform) = self.host_platform {
            platform.append(&mut s);
        }
        s
    }
    fn check_at(&self, now: u64) -> Result<()> {
        if self.expires <= now || self.expires - now > LIFETIME {
            Err(Error::Expired)
        } else {
            Ok(())
        }
    }
    pub(super) fn current(&self) -> Result<()> {
        self.check_at(unix_time()?)
    }
    pub(super) fn proof(&self, peer: EndpointId) -> Result<Hmac<Sha256>> {
        self.current()?;
        if peer == self.target.id {
            return Err(Error::Trust);
        }
        let mut h = Hmac::<Sha256>::new_from_slice(&*self.token).map_err(|_| Error::Trust)?;
        h.update(PAIR_ALPN);
        if self.target.relays.len() > 1 {
            h.update(b"NVP4");
        }
        h.update(&self.target.bytes());
        h.update(peer.as_bytes());
        h.update(&self.expires.to_be_bytes());
        Ok(h)
    }
}
