//! End-to-end encryption, as `docs/encryption-protocol.md` describes it. Nothing here talks to the network.
//! A value that comes from the relay is only a hint until a function of this module has checked it.
pub mod codec;
pub mod files;
pub mod keys;
pub mod log;
pub mod meeting;
pub mod seal;
pub mod trust;

use rand_core::{OsRng, RngCore};

pub(crate) fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    OsRng.fill_bytes(&mut bytes);
    bytes
}

#[cfg(test)]
mod vectors;
