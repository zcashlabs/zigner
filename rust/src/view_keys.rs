//! Account 0's Orchard incoming viewing keys, used only to label outputs.
//!
//! The keys say whether an output pays this account: to its change (internal)
//! scope, to one of its own (external) addresses, or to someone else. They
//! come from Zigner's own seed, never from the request.
//!
//! While the app is unlocked, Kotlin loads the stored keys into [`SESSION`]
//! through JNI (`loadViewKeys`); the review reads them there, so they never
//! reach Dart. A wrong or tampered key can only cause a refusal: signing
//! recomputes every label from the seed and refuses if any differs (see
//! `api::vizor::sign_batch_with`).
//!
//! Only the encoded bytes are kept, wiped on drop: the Orchard key types do not
//! wipe themselves, so a parsed [`ViewKeys`] lives only for one review or
//! signing call (on the secret thread, whose stack is unmapped afterwards).

use std::sync::Mutex;

use orchard::keys::{FullViewingKey, IncomingViewingKey, Scope};
use zeroize::Zeroizing;

use crate::error_code::ErrorCode;

/// The length of the encoded keys (see [`ViewKeys::parse`]).
pub(crate) const VIEW_KEYS_BYTES: usize = 134;
const PAYLOAD_VERSION: u8 = 1;
const NETWORK_TESTNET: u8 = 1;
/// The only account Zigner signs for.
const ACCOUNT: u32 = 0;

/// Encoded keys, always [`VIEW_KEYS_BYTES`] long, wiped on drop.
pub(crate) type EncodedViewKeys = Zeroizing<Vec<u8>>;

/// How an output relates to this signer's account.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Class {
    /// Not an address of this account: the money leaves it.
    NotThisAccount = 0,
    /// One of this account's own (external) addresses.
    OwnExternal = 1,
    /// This account's change (internal) scope.
    Change = 2,
}

pub(crate) struct ViewKeys {
    external: IncomingViewingKey,
    internal: IncomingViewingKey,
}

impl ViewKeys {
    pub(crate) fn from_fvk(fvk: &FullViewingKey) -> Self {
        Self {
            external: fvk.to_ivk(Scope::External),
            internal: fvk.to_ivk(Scope::Internal),
        }
    }

    /// Parses the encoding below; anything else fails with [`ErrorCode::ViewKeys`].
    ///
    /// ```text
    /// offset size field
    /// 0      1    payload version (1)
    /// 1      1    network (1 = testnet)
    /// 2      4    account index, u32 little-endian (0)
    /// 6      64   external IVK (dk || ivk)
    /// 70     64   internal IVK
    /// ```
    pub(crate) fn parse(blob: &[u8]) -> Result<Self, ErrorCode> {
        let blob: &[u8; VIEW_KEYS_BYTES] = blob.try_into().map_err(|_| ErrorCode::ViewKeys)?;
        if blob[0] != PAYLOAD_VERSION
            || blob[1] != NETWORK_TESTNET
            || blob[2..6] != ACCOUNT.to_le_bytes()
        {
            return Err(ErrorCode::ViewKeys);
        }
        let ivk = |range: std::ops::Range<usize>| -> Result<IncomingViewingKey, ErrorCode> {
            let bytes: &[u8; 64] = blob[range].try_into().map_err(|_| ErrorCode::ViewKeys)?;
            Option::from(IncomingViewingKey::from_bytes(bytes)).ok_or(ErrorCode::ViewKeys)
        };
        Ok(Self {
            external: ivk(6..70)?,
            internal: ivk(70..134)?,
        })
    }

    pub(crate) fn encode(&self) -> EncodedViewKeys {
        let mut blob = Zeroizing::new(vec![0u8; VIEW_KEYS_BYTES]);
        blob[0] = PAYLOAD_VERSION;
        blob[1] = NETWORK_TESTNET;
        blob[2..6].copy_from_slice(&ACCOUNT.to_le_bytes());
        blob[6..70].copy_from_slice(&Zeroizing::new(self.external.to_bytes())[..]);
        blob[70..134].copy_from_slice(&Zeroizing::new(self.internal.to_bytes())[..]);
        blob
    }

    /// The same test as `FullViewingKey::scope_for_address`, from the
    /// incoming viewing keys alone.
    pub(crate) fn classify(&self, recipient: &orchard::Address) -> Class {
        let d = recipient.diversifier();
        if self.external.address(d) == *recipient {
            Class::OwnExternal
        } else if self.internal.address(d) == *recipient {
            Class::Change
        } else {
            Class::NotThisAccount
        }
    }
}

/// Keys live only in the current generation. A clear invalidates loads already underway.
struct Session {
    generation: Option<u64>,
    keys: Option<EncodedViewKeys>,
}

static SESSION: Mutex<Session> = Mutex::new(Session {
    generation: Some(0),
    keys: None,
});

pub(crate) fn load(blob: &[u8]) -> Result<(), ErrorCode> {
    if blob.len() != VIEW_KEYS_BYTES {
        return Err(ErrorCode::ViewKeys);
    }
    load_validated(|| {
        let encoded = Zeroizing::new(blob.to_vec());
        // Parsed scalars stay off the caller's long-lived stack.
        crate::secure_thread::run(move || {
            ViewKeys::parse(&encoded)?;
            Ok(encoded)
        })
    })
}

fn load_validated(
    validate: impl FnOnce() -> Result<EncodedViewKeys, ErrorCode>,
) -> Result<(), ErrorCode> {
    let generation = SESSION
        .lock()
        .map_err(|_| ErrorCode::Internal)?
        .generation
        .ok_or(ErrorCode::Internal)?;
    let encoded = validate()?;
    let mut session = SESSION.lock().map_err(|_| ErrorCode::Internal)?;
    if session.generation != Some(generation) {
        return Err(ErrorCode::Internal);
    }
    session.keys = Some(encoded);
    Ok(())
}

pub(crate) fn clear() {
    let mut session = SESSION
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    session.keys = None;
    session.generation = session.generation.and_then(|epoch| epoch.checked_add(1));
}

pub(crate) fn session() -> Option<EncodedViewKeys> {
    SESSION.lock().ok()?.keys.clone()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::test_fixtures::{account_fvk, foreign_fvk};

    /// Session state is process-wide; tests that touch it hold this lock.
    pub(crate) static SESSION_TEST_LOCK: Mutex<()> = Mutex::new(());

    pub(crate) fn lock_session() -> std::sync::MutexGuard<'static, ()> {
        SESSION_TEST_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    #[test]
    fn classify_agrees_with_scope_for_address() {
        let fvk = account_fvk();
        let keys = ViewKeys::from_fvk(&fvk);
        for scope in [Scope::External, Scope::Internal] {
            for index in [0u32, 1, 5] {
                let address = fvk.address_at(index, scope);
                let expected = match fvk.scope_for_address(&address) {
                    Some(Scope::External) => Class::OwnExternal,
                    Some(Scope::Internal) => Class::Change,
                    None => Class::NotThisAccount,
                };
                assert_eq!(keys.classify(&address), expected);
                assert_ne!(expected, Class::NotThisAccount);
            }
        }
        for scope in [Scope::External, Scope::Internal] {
            let foreign = foreign_fvk().address_at(0u32, scope);
            assert_eq!(fvk.scope_for_address(&foreign), None);
            assert_eq!(keys.classify(&foreign), Class::NotThisAccount);
        }
    }

    #[test]
    fn view_key_blob_round_trips() {
        let fvk = account_fvk();
        let blob = ViewKeys::from_fvk(&fvk).encode();
        let parsed = ViewKeys::parse(&blob[..]).unwrap();
        assert_eq!(parsed.encode(), blob);
        let address = fvk.address_at(3u32, Scope::Internal);
        assert_eq!(parsed.classify(&address), Class::Change);
    }

    #[test]
    fn malformed_blobs_are_refused() {
        let blob = ViewKeys::from_fvk(&account_fvk()).encode();
        let mutate = |f: &dyn Fn(&mut [u8; VIEW_KEYS_BYTES])| {
            let mut copy: [u8; VIEW_KEYS_BYTES] = blob[..].try_into().unwrap();
            f(&mut copy);
            ViewKeys::parse(&copy).err()
        };
        assert_eq!(mutate(&|b| b[0] = 2), Some(ErrorCode::ViewKeys));
        assert_eq!(mutate(&|b| b[1] = 0), Some(ErrorCode::ViewKeys));
        assert_eq!(mutate(&|b| b[2] = 1), Some(ErrorCode::ViewKeys));
        // A non-canonical scalar: all ones in the ivk half.
        assert_eq!(mutate(&|b| b[38..70].fill(0xff)), Some(ErrorCode::ViewKeys));
        assert_eq!(
            ViewKeys::parse(&blob[..133]).err(),
            Some(ErrorCode::ViewKeys)
        );
        assert_eq!(
            ViewKeys::parse(&[blob.to_vec(), vec![0]].concat()).err(),
            Some(ErrorCode::ViewKeys)
        );
    }

    #[test]
    fn a_clear_during_validation_rejects_the_stale_load() {
        let _guard = lock_session();
        clear();
        let encoded = ViewKeys::from_fvk(&account_fvk()).encode();
        let stale = load_validated(|| {
            clear();
            Ok(encoded)
        });
        assert_eq!(stale, Err(ErrorCode::Internal));
        assert!(session().is_none());
    }

    #[test]
    fn load_then_clear_leaves_no_session() {
        let _guard = lock_session();
        let blob = ViewKeys::from_fvk(&account_fvk()).encode();
        clear();
        assert!(session().is_none());
        load(&blob[..]).unwrap();
        assert_eq!(session().unwrap(), blob);
        // An invalid blob leaves the previous keys in place.
        assert_eq!(load(&[0u8; 10]), Err(ErrorCode::ViewKeys));
        assert_eq!(session().unwrap(), blob);
        clear();
        assert!(session().is_none());
    }
}
