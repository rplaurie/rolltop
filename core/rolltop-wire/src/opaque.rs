//! The OPAQUE cipher suite and its parameters, for the client and the server.
//!
//! OPAQUE (RFC 9807) lets the client prove it knows the password without the server
//! ever seeing it. Use the types and parameter functions here rather than
//! `opaque_ke` directly, so both sides always agree.
//!
//! **Fixed once accounts exist:** the OPRF and its group, the envelope, Argon2id and
//! its cost, the absence of custom identifiers, and the credential identifier. Each
//! goes into the stored registration record or the `export_key` that wraps the
//! account master key. After a change, passwords stop working. A new choice needs a
//! second suite next to this one, and moves each account when its owner next types
//! the password.
//!
//! The key exchange and [`LOGIN_CONTEXT`] aren't stored, so changing them only locks
//! out older versions of the app.
//!
//! # Credential identifier
//!
//! `ServerRegistration::start` and `ServerLogin::start` take a credential identifier,
//! which selects the account's OPRF key. Always pass the 32 raw bytes of the account's
//! `lookup_id`, `HMAC(server pepper, identity)`. It must be the same at sign-up, every
//! sign-in, password change and reset. The server can work it out from an identity,
//! whether or not the account exists, and has it in the account's row when a request
//! carries only a session token.
//!
//! # Argon2id cost
//!
//! 256 MiB of memory, 3 passes, 1 lane, version 0x13, 64 bytes of output, and 16 zero
//! bytes as the salt.
//!
//! - It takes about half a second on an M5 Pro. The app supports only Apple silicon,
//!   where 256 MiB is affordable even on the smallest 8 GB Mac.
//! - Memory is what makes guessing expensive on GPUs. This is 4 times the 64 MiB that
//!   RFC 9106 recommends for memory-constrained machines, with the same 3 passes.
//! - The Rust implementation runs lanes one after the other. More lanes would only
//!   help an attacker, who can run them in parallel.
//! - The salt can be constant because the input is already unique per account: it is
//!   the output of an OPRF whose key depends on the account. RFC 9807 does the same.
//!
//! Only `ClientRegistration::finish` and `ClientLogin::finish` run Argon2id. The
//! server never does, and depends on this crate without the `client` feature, which
//! leaves Argon2id out of its build.

use opaque_ke::ciphersuite::CipherSuite;
use opaque_ke::errors::InternalError;
use opaque_ke::generic_array::{ArrayLength, GenericArray};
use opaque_ke::{Identifiers, Ristretto255, TripleDh, ksf};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::bytes;

pub use opaque_ke::errors::ProtocolError;
/// The random number generator to pass to OPAQUE. In a Worker it uses the host's
/// `crypto.getRandomValues`.
pub use rand::rngs::OsRng;

/// Argon2id memory, in KiB (256 MiB).
pub const ARGON2_MEMORY_KIB: u32 = 256 * 1024;
/// Argon2id passes over the memory.
pub const ARGON2_PASSES: u32 = 3;
/// Argon2id lanes.
pub const ARGON2_LANES: u32 = 1;

/// Names the protocol in every sign-in, so that its messages can't be used in
/// another one.
pub const LOGIN_CONTEXT: &[u8] = b"rolltop sign-in v1";

/// ristretto255 with SHA-512 for the OPRF, 3DH over ristretto255 with SHA-512 for the
/// key exchange, and Argon2id for the password.
pub struct RolltopSuite;

impl CipherSuite for RolltopSuite {
    type OprfCs = Ristretto255;
    type KeyExchange = TripleDh<Ristretto255, sha2::Sha512>;
    type Ksf = PasswordStretcher;
}

/// Argon2id at the cost above. There is no way to set another cost.
#[derive(Default)]
pub struct PasswordStretcher(());

impl ksf::Ksf for PasswordStretcher {
    #[cfg(feature = "client")]
    fn hash<L: ArrayLength<u8>>(
        &self,
        input: GenericArray<u8, L>,
    ) -> Result<GenericArray<u8, L>, InternalError> {
        let mut output = GenericArray::default();
        argon2id(&input, &[0; 16], &mut output).map_err(|_| InternalError::KsfError)?;
        Ok(output)
    }

    /// Without the `client` feature there is no Argon2id, and the client steps fail.
    #[cfg(not(feature = "client"))]
    fn hash<L: ArrayLength<u8>>(
        &self,
        _input: GenericArray<u8, L>,
    ) -> Result<GenericArray<u8, L>, InternalError> {
        Err(InternalError::KsfError)
    }
}

/// Argon2id at the cost above.
#[cfg(feature = "client")]
fn argon2id(input: &[u8], salt: &[u8; 16], output: &mut [u8]) -> argon2::Result<()> {
    use argon2::{Algorithm, Argon2, Params, Version};

    let params = Params::new(ARGON2_MEMORY_KIB, ARGON2_PASSES, ARGON2_LANES, None)?;
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params).hash_password_into(input, salt, output)
}

/// Stretches a password for use on this Mac only, at the same cost as signing in. It has
/// nothing to do with OPAQUE, whose input is already different for each account. This one
/// isn't, so `salt` must be random.
#[cfg(feature = "client")]
pub fn stretch_locally(password: &[u8], salt: &[u8; 16], output: &mut [u8; 64]) {
    argon2id(password, salt, output).expect("the lengths and the cost are allowed");
}

/// The server's long-term secret: `serialize` it into a Worker secret. Without it, no
/// account can sign in again.
pub type ServerSetup = opaque_ke::ServerSetup<RolltopSuite>;
/// The registration record the server stores for an account.
pub type ServerRegistration = opaque_ke::ServerRegistration<RolltopSuite>;
/// What the server keeps between the two halves of a sign-in.
pub type ServerLogin = opaque_ke::ServerLogin<RolltopSuite>;
/// What the client keeps while it registers a password.
pub type ClientRegistration = opaque_ke::ClientRegistration<RolltopSuite>;
/// What the client keeps while it signs in.
pub type ClientLogin = opaque_ke::ClientLogin<RolltopSuite>;

/// Client to server: start registering a password.
pub type RegistrationRequest = opaque_ke::RegistrationRequest<RolltopSuite>;
/// Server to client: answer to [`RegistrationRequest`].
pub type RegistrationResponse = opaque_ke::RegistrationResponse<RolltopSuite>;
/// Client to server: the record to store.
pub type RegistrationUpload = opaque_ke::RegistrationUpload<RolltopSuite>;
/// Client to server: start signing in (KE1).
pub type CredentialRequest = opaque_ke::CredentialRequest<RolltopSuite>;
/// Server to client: answer to [`CredentialRequest`] (KE2).
pub type CredentialResponse = opaque_ke::CredentialResponse<RolltopSuite>;
/// Client to server: proof of the password (KE3).
pub type CredentialFinalization = opaque_ke::CredentialFinalization<RolltopSuite>;

/// Parameters for `ClientRegistration::finish`.
pub fn client_registration_parameters()
-> opaque_ke::ClientRegistrationFinishParameters<'static, 'static, RolltopSuite> {
    opaque_ke::ClientRegistrationFinishParameters::new(IDENTIFIERS, None)
}

/// Parameters for `ClientLogin::finish`.
pub fn client_login_parameters()
-> opaque_ke::ClientLoginFinishParameters<'static, 'static, 'static, RolltopSuite> {
    opaque_ke::ClientLoginFinishParameters::new(Some(LOGIN_CONTEXT), IDENTIFIERS, None)
}

/// Parameters for `ServerLogin::start` and `ServerLogin::finish`.
pub fn server_login_parameters() -> opaque_ke::ServerLoginParameters<'static, 'static> {
    opaque_ke::ServerLoginParameters {
        context: Some(LOGIN_CONTEXT),
        identifiers: IDENTIFIERS,
    }
}

/// No custom identifiers: OPAQUE then uses the two public keys.
const IDENTIFIERS: Identifiers<'static> = Identifiers {
    client: None,
    server: None,
};

/// An OPAQUE message with a fixed length on the wire.
pub trait OpaqueMessage: Sized {
    /// Length in bytes.
    const LEN: usize;
    fn to_bytes(&self) -> Vec<u8>;
    /// `None` if the length is wrong or the contents aren't valid group elements.
    fn from_bytes(bytes: &[u8]) -> Option<Self>;
}

macro_rules! opaque_messages {
    ($($message:ty: $len:literal),* $(,)?) => {
        $(impl OpaqueMessage for $message {
            const LEN: usize = $len;

            fn to_bytes(&self) -> Vec<u8> {
                self.serialize().to_vec()
            }

            fn from_bytes(bytes: &[u8]) -> Option<Self> {
                // opaque-ke ignores trailing bytes, so check the length first.
                if bytes.len() != Self::LEN {
                    return None;
                }
                Self::deserialize(bytes).ok()
            }
        })*
    };
}

opaque_messages! {
    RegistrationRequest: 32,
    RegistrationResponse: 64,
    RegistrationUpload: 192,
    CredentialRequest: 96,
    CredentialResponse: 320,
    CredentialFinalization: 64,
}

/// An OPAQUE message in a request or response. It is base64url text in JSON, and is
/// checked while parsing. `Debug` hides the contents.
#[derive(Clone, PartialEq, Eq)]
pub struct Message<T>(pub T);

impl<T> std::fmt::Debug for Message<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Message(..)")
    }
}

impl<T: OpaqueMessage> Serialize for Message<T> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&bytes::encode(&self.0.to_bytes()))
    }
}

impl<'de, T: OpaqueMessage> Deserialize<'de> for Message<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = String::deserialize(deserializer)?;
        bytes::decode(&text)
            .and_then(|bytes| T::from_bytes(&bytes))
            .map(Self)
            .ok_or_else(|| serde::de::Error::custom("invalid OPAQUE message"))
    }
}

#[cfg(all(test, feature = "client"))]
mod tests {
    use opaque_ke::ksf::Ksf;

    use super::*;

    /// Fixed forever. From OpenSSL 3.6:
    /// `openssl kdf -keylen 64 -kdfopt hexpass:<64 × 07> -kdfopt hexsalt:<16 × 00>
    /// -kdfopt iter:3 -kdfopt memcost:262144 -kdfopt lanes:1 ARGON2ID`.
    #[test]
    fn argon2id_cost_is_pinned() {
        let output = PasswordStretcher::default()
            .hash(GenericArray::from([7u8; 64]))
            .unwrap();
        let hex: String = output.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "981958b7b694c8e818f2aab98bf4f7c62184776ee816a22791ca6dff48067af0\
             f725b1d8bcbed43ac7fe08df74941ed6bfafd1fe2266efd9ab89d7bdd5775595"
        );
    }
}
