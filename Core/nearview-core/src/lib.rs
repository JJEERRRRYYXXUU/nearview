//! Nearview protocol, native viewer session and deterministic control policies.
#![forbid(unsafe_code)]

pub mod abr;
pub mod approval;
pub mod display;
pub mod input;
pub mod media;
mod network;
pub mod p2p;
pub mod pairing;
pub mod pipeline;
pub mod quality;
pub mod session;
mod stats;
pub mod trackpad;
pub mod transport;
pub mod typing;
pub mod viewport;
pub mod wire;

pub type Result<T> = std::result::Result<T, Error>;

/// Deliberately excludes the endpoint, invitation, key material and user input.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("Malformed message")]
    Malformed,
    #[error("Unsupported message or negotiation")]
    Unsupported,
    #[error("Invalid private endpoint")]
    Endpoint,
    #[error("Identity or enrollment rejected")]
    Trust,
    #[error("Invitation expired or already consumed")]
    Expired,
    #[error("Action requires current local approval")]
    ViewOnly,
    #[error("Invalid session state")]
    State,
    #[error("Connection interrupted")]
    Transport,
    #[error("Session timed out")]
    Timeout,
    #[error("The host ended this share")]
    Stopped,
    #[error("Hardware media pipeline unavailable")]
    Media,
}

pub(crate) fn nonce() -> Result<u64> {
    let mut bytes = [0; 8];
    loop {
        getrandom::fill(&mut bytes).map_err(|_| Error::Trust)?;
        let id = u64::from_be_bytes(bytes);
        if id != 0 {
            return Ok(id);
        }
    }
}
