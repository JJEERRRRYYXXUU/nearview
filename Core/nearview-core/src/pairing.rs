//! The invitation never authorizes input or replaces a saved peer.
//! Tokens are temporary secrets. Debug output intentionally omits all fields.
use crate::{wire::Reader, Error, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use std::{
    fmt,
    net::IpAddr,
    str::FromStr,
    sync::atomic::{AtomicBool, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

pub const LIFETIME: u64 = 120;
pub const PORT: u16 = 49514;
const PREFIX: &str = "nearview://pair/";

pub fn unix_time() -> Result<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Expired)?
        .as_secs())
}

#[derive(Clone, Copy)]
pub struct Pin([u8; 16]);
impl Pin {
    pub fn certificate(der: &[u8]) -> Self {
        let mut bytes = [0; 16];
        bytes.copy_from_slice(&Sha256::digest(der)[..16]);
        Self(bytes)
    }
    pub fn bytes(&self) -> [u8; 16] {
        self.0
    }
    pub fn matches(&self, der: &[u8]) -> bool {
        *self == Self::certificate(der)
    }
    pub fn display(&self) -> String {
        self.0
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| format!("{:02X}{:02X}", c[0], c[1]))
            .collect::<Vec<_>>()
            .join(" ")
    }
}
impl PartialEq for Pin {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.ct_eq(&other.0))
    }
}
impl Eq for Pin {}
impl fmt::Debug for Pin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Pin(redacted)")
    }
}
impl FromStr for Pin {
    type Err = Error;
    fn from_str(text: &str) -> Result<Self> {
        let compact: String = text
            .chars()
            .filter(|c| *c != '-' && !c.is_whitespace())
            .collect();
        if compact.len() != 32 || !compact.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Error::Trust);
        }
        let mut bytes = [0; 16];
        for (i, b) in bytes.iter_mut().enumerate() {
            *b = u8::from_str_radix(&compact[i * 2..i * 2 + 2], 16).map_err(|_| Error::Trust)?;
        }
        Ok(Self(bytes))
    }
}

pub fn private_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(x) => x.is_private() || (u32::from(x) & 0xffc0_0000) == 0x6440_0000,
        IpAddr::V6(x) => x.octets()[0] & 0xfe == 0xfc,
    }
}
pub fn overlay(address: &str) -> bool {
    match address.parse::<IpAddr>() {
        Ok(ip) => private_address(ip) && !matches!(ip,IpAddr::V4(x) if x.is_private()),
        Err(_) => canonical(address).is_ok_and(|s| s.ends_with(".ts.net")),
    }
}
pub fn canonical(address: &str) -> Result<String> {
    if address.len() > 253 || !address.is_ascii() {
        return Err(Error::Endpoint);
    }
    if let Ok(ip) = address.parse::<IpAddr>() {
        if !private_address(ip)
            || (ip.is_ipv6() && (address.len() > 39 || address.contains('.')))
            || (ip.is_ipv4() && address != ip.to_string())
        {
            return Err(Error::Endpoint);
        }
        return Ok(ip.to_string());
    }
    let name = address.to_ascii_lowercase();
    if ![
        ".ts.net",
        ".local",
        ".lan",
        ".internal",
        ".home.arpa",
        ".private",
    ]
    .iter()
    .any(|v| name.ends_with(v))
        || name.split('.').any(|label| {
            !(1..=63).contains(&label.len())
                || label.starts_with('-')
                || label.ends_with('-')
                || !label
                    .bytes()
                    .all(|v| v.is_ascii_alphanumeric() || v == b'-')
        })
    {
        return Err(Error::Endpoint);
    }
    Ok(name)
}

/// A display hint, never an input to address selection, trust or approval.
/// A missing field is the original Mac host format, byte for byte.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum HostPlatform {
    Macos,
    Windows,
    Linux,
    Unknown,
}
impl HostPlatform {
    pub fn name(self) -> &'static str {
        match self {
            Self::Macos => "macos",
            Self::Windows => "windows",
            Self::Linux => "linux",
            Self::Unknown => "unknown",
        }
    }
    pub(crate) fn split(text: &str) -> Result<(&str, Option<Self>)> {
        let Some((base, query)) = text.split_once('?') else {
            return Ok((text, None));
        };
        let platform = match query {
            "host_platform=macos" => Self::Macos,
            "host_platform=windows" => Self::Windows,
            "host_platform=linux" => Self::Linux,
            "host_platform=unknown" => Self::Unknown,
            _ => return Err(Error::Malformed),
        };
        Ok((base, Some(platform)))
    }
    pub(crate) fn append(self, output: &mut String) {
        output.push_str("?host_platform=");
        output.push_str(self.name());
    }
}

pub struct Invitation {
    pub host_platform: Option<HostPlatform>,
    addresses: Vec<String>,
    port: u16,
    host: Pin,
    expires: u64,
    token: Zeroizing<[u8; 24]>,
}
impl fmt::Debug for Invitation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Invitation(redacted)")
    }
}
impl Invitation {
    pub fn addresses(&self) -> &[String] {
        &self.addresses
    }
    pub fn port(&self) -> u16 {
        self.port
    }
    pub fn host(&self) -> Pin {
        self.host
    }
    pub fn expires(&self) -> u64 {
        self.expires
    }
    pub fn valid_at(&self, now: u64) -> bool {
        self.expires > now && self.expires - now <= LIFETIME
    }
    fn checked(
        addresses: Vec<String>,
        port: u16,
        host: Pin,
        expires: u64,
        token: Zeroizing<[u8; 24]>,
        now: u64,
    ) -> Result<Self> {
        if port == 0 || !(1..=8).contains(&addresses.len()) || token.iter().all(|b| *b == 0) {
            return Err(Error::Malformed);
        }
        let mut unique = Vec::new();
        for name in &addresses {
            let value = canonical(name)?;
            if unique.contains(&value) {
                return Err(Error::Endpoint);
            }
            unique.push(value);
        }
        let offer = Self {
            host_platform: None,
            addresses,
            port,
            host,
            expires,
            token,
        };
        if !offer.valid_at(now) {
            return Err(Error::Expired);
        }
        Ok(offer)
    }
    pub fn issue(addresses: Vec<String>, port: u16, host: Pin, now: u64) -> Result<Self> {
        let mut token = Zeroizing::new([0; 24]);
        getrandom::fill(&mut *token).map_err(|_| Error::Trust)?;
        Self::checked(
            addresses,
            port,
            host,
            now.checked_add(LIFETIME).ok_or(Error::Expired)?,
            token,
            now,
        )
    }
    pub fn parse(text: &str, now: u64) -> Result<Self> {
        if text.len() > 2800 || !text.is_ascii() {
            return Err(Error::Malformed);
        }
        let (payload, host_platform) = HostPlatform::split(text)?;
        let encoded = payload.strip_prefix(PREFIX).ok_or(Error::Malformed)?;
        let bytes = Zeroizing::new(
            URL_SAFE_NO_PAD
                .decode(encoded)
                .map_err(|_| Error::Malformed)?,
        );
        let mut r = Reader(&bytes);
        if r.u8()? != 1 {
            return Err(Error::Unsupported);
        }
        let expires = r.u64()?;
        let port = r.u16()?;
        let host = Pin(r.array()?);
        let token = Zeroizing::new(r.array()?);
        let count = r.u8()?;
        if !(1..=8).contains(&count) {
            return Err(Error::Malformed);
        }
        let mut names = Vec::with_capacity(count.into());
        for _ in 0..count {
            let length = r.u8()?;
            names.push(
                std::str::from_utf8(r.take(length as usize)?)
                    .map_err(|_| Error::Malformed)?
                    .to_owned(),
            );
        }
        r.finish()?;
        let mut offer = Self::checked(names, port, host, expires, token, now)?;
        offer.host_platform = host_platform;
        if offer.compact().as_str() != text {
            return Err(Error::Malformed);
        }
        Ok(offer)
    }
    pub fn compact(&self) -> Zeroizing<String> {
        let mut data = Zeroizing::new(Vec::with_capacity(2100));
        data.push(1);
        data.extend_from_slice(&self.expires.to_be_bytes());
        data.extend_from_slice(&self.port.to_be_bytes());
        data.extend_from_slice(&self.host.0);
        data.extend_from_slice(&*self.token);
        data.push(self.addresses.len() as u8);
        for address in &self.addresses {
            data.push(address.len() as u8);
            data.extend_from_slice(address.as_bytes());
        }
        let mut output = Zeroizing::new(String::with_capacity(2800));
        output.push_str(PREFIX);
        URL_SAFE_NO_PAD.encode_string(&*data, &mut output);
        if let Some(platform) = self.host_platform {
            platform.append(&mut output);
        }
        output
    }
    fn mac(&self, viewer: Pin, now: u64) -> Result<Hmac<Sha256>> {
        if !self.valid_at(now) {
            return Err(Error::Expired);
        }
        if viewer == self.host {
            return Err(Error::Trust);
        }
        let mut mac = Hmac::<Sha256>::new_from_slice(&*self.token).map_err(|_| Error::Trust)?;
        mac.update(&self.host.0);
        mac.update(&viewer.0);
        mac.update(&self.expires.to_be_bytes());
        Ok(mac)
    }
    pub fn proof(&self, viewer: Pin, now: u64) -> Result<Zeroizing<[u8; 32]>> {
        Ok(Zeroizing::new(
            self.mac(viewer, now)?.finalize().into_bytes().into(),
        ))
    }
}

/// Consume only a valid proof, once, before asking the owner to approve the leaf.
pub struct Gate {
    offer: Invitation,
    used: AtomicBool,
}
impl Gate {
    pub fn new(offer: Invitation) -> Self {
        Self {
            offer,
            used: AtomicBool::new(false),
        }
    }
    pub fn consume(&self, peer: Pin, proof: &[u8], now: u64) -> Result<()> {
        self.offer
            .mac(peer, now)?
            .verify_slice(proof)
            .map_err(|_| Error::Trust)?;
        self.used
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .map_err(|_| Error::Expired)?;
        Ok(())
    }
}

/// A coarse, optional display hint sent only during enrollment. Never use it
/// for routing, trust, session admission or selection of a control lease.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ViewerKind(u8);

impl ViewerKind {
    const NAMES: [&'static str; 8] = [
        "unknown",
        "iphone",
        "ipad",
        "android_phone",
        "android_tablet",
        "mac",
        "windows",
        "linux",
    ];
    pub fn named(name: &str) -> Self {
        Self(Self::NAMES.iter().position(|s| *s == name).unwrap_or(0) as u8)
    }
    pub fn from_tag(tag: u8) -> Self {
        Self(if (tag as usize) < Self::NAMES.len() {
            tag
        } else {
            0
        })
    }
    pub fn name(self) -> &'static str {
        Self::NAMES[self.0 as usize]
    }
    pub fn tag(self) -> u8 {
        self.0
    }
}
