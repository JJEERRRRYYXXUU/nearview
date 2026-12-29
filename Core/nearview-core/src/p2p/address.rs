//! A publishable identifier is not authority. The invitation secret is valid
//! for one approval only. Saved destinations never contain the secret.
use super::*;
use crate::pairing::{unix_time, Pin, LIFETIME};
use crate::wire::Reader;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::net::SocketAddr;
use zeroize::Zeroizing;

pub const PREFIX: &str = "nearview://pair/3/";
pub const SAVED: &str = "nv3.";
pub const PORT: u16 = 49515;
const RELAY_MAX: usize = 240;

#[derive(Clone, PartialEq, Eq)]
pub enum Policy {
    Auto,
    DirectOnly,
    Custom(RelayUrl),
}
impl Policy {
    pub fn parse(value: &str) -> Result<Self> {
        match value {
            "auto" => Ok(Self::Auto),
            "direct_only" => Ok(Self::DirectOnly),
            other => Ok(Self::Custom(parse_relay(other)?)),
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
    pub(super) relay: Option<RelayUrl>,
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
        self.relay.is_some()
    }
    pub(super) fn pin_only(id: EndpointId) -> Self {
        Self {
            id,
            lan: None,
            relay: None,
        }
    }
    pub fn saved(&self) -> String {
        format!("{SAVED}{}", B64.encode(self.bytes()))
    }
    pub fn restore(value: &str) -> Result<Self> {
        if value.len() > 520 {
            return Err(Error::Malformed);
        }
        let data = B64
            .decode(value.strip_prefix(SAVED).ok_or(Error::Malformed)?)
            .map_err(|_| Error::Malformed)?;
        let mut r = Reader(&data);
        let result = Self::read(&mut r)?;
        r.finish()?;
        if result.saved() != value {
            return Err(Error::Malformed);
        }
        Ok(result)
    }
    fn bytes(&self) -> Vec<u8> {
        let mut data = self.id.as_bytes().to_vec();
        let lan = self.lan.map(|s| s.to_string()).unwrap_or_default();
        let hint = self
            .relay
            .as_ref()
            .map(|s| s.to_string())
            .unwrap_or_default();
        data.push(lan.len() as u8);
        data.extend_from_slice(lan.as_bytes());
        data.push(hint.len() as u8);
        data.extend_from_slice(hint.as_bytes());
        data
    }
    fn read(reader: &mut Reader<'_>) -> Result<Self> {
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
        let relay = match field(RELAY_MAX)? {
            "" => None,
            hint => Some(parse_relay(hint)?),
        };
        Ok(Self { id, lan, relay })
    }
}

pub struct Invite {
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
            target,
            expires: unix_time()?.checked_add(LIFETIME).ok_or(Error::Expired)?,
            token,
        })
    }
    pub fn parse_at(code: &str, now: u64) -> Result<Self> {
        if code.len() > 550 {
            return Err(Error::Malformed);
        }
        let data = Zeroizing::new(
            B64.decode(code.strip_prefix(PREFIX).ok_or(Error::Malformed)?)
                .map_err(|_| Error::Malformed)?,
        );
        let mut reader = Reader(&data);
        if reader.take(4)? != b"NVP3" {
            return Err(Error::Unsupported);
        }
        let target = Destination::read(&mut reader)?;
        let expires = reader.u64()?;
        let token = Zeroizing::new(reader.array()?);
        reader.finish()?;
        let result = Self {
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
        let mut bytes = Zeroizing::new(Vec::from(*b"NVP3"));
        bytes.extend(self.target.bytes());
        bytes.extend(self.expires.to_be_bytes());
        bytes.extend_from_slice(&*self.token);
        let mut s = Zeroizing::new(String::from(PREFIX));
        B64.encode_string(&*bytes, &mut s);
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
        h.update(&self.target.bytes());
        h.update(peer.as_bytes());
        h.update(&self.expires.to_be_bytes());
        Ok(h)
    }
}
