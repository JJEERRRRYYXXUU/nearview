//! Windows desktop adapters are isolated from the transport, media wire format
//! and input authority so the production state machines can run on CI too.
#![deny(unsafe_op_in_unsafe_fn)]
pub mod audio;
pub mod control;
pub mod dashboard;
pub mod host;
#[cfg(windows)]
pub mod native;
pub mod packets;
pub mod roster;
pub mod route;
pub mod screen;
pub mod stream;

use nearview_core::{Error, Result};

fn nonce() -> Result<u64> {
    loop {
        let n = getrandom::u64().map_err(|_| Error::Trust)?;
        if n != 0 {
            return Ok(n);
        }
    }
}
