//! BIP-39 seed derivation from the decrypted vault payload.
//!
//! The vault stores `[entropy length | entropy | NFKD-normalized UTF-8
//! passphrase]` (Kotlin `SeedMaterial.pack`). The mnemonic sentence, the salt
//! and the seed are built in buffers that are wiped when dropped, so the
//! phrase is never held in memory that cannot be cleared.

use std::sync::LazyLock;

use pbkdf2::pbkdf2_hmac;
use sha2::{Digest, Sha256, Sha512};
use zeroize::{Zeroize, Zeroizing};

use crate::error_code::ErrorCode;

/// The English BIP-39 word list, shared with Kotlin.
const WORD_LIST: &str = include_str!("../../android/app/src/main/res/raw/bip39_english.txt");
const ENTROPY_SIZES: [usize; 5] = [16, 20, 24, 28, 32];
const MAX_WORDS: usize = 24;
const MAX_PASSPHRASE_BYTES: usize = 1024;
/// The largest valid vault payload: length byte, 32 bytes of entropy and the
/// longest passphrase.
pub(crate) const MAX_PAYLOAD_BYTES: usize = 1 + 32 + MAX_PASSPHRASE_BYTES;
const PBKDF2_ROUNDS: u32 = 2048;

static WORDS: LazyLock<Vec<&'static str>> = LazyLock::new(|| WORD_LIST.lines().collect());

/// A 64-byte BIP-39 seed on the heap, wiped when dropped.
pub(crate) struct SecretSeed(Box<Zeroizing<[u8; 64]>>);

impl SecretSeed {
    fn zeroed() -> Self {
        Self(Box::new(Zeroizing::new([0; 64])))
    }

    pub(crate) fn as_bytes(&self) -> &[u8; 64] {
        &self.0
    }

    #[cfg(test)]
    pub(crate) fn from_bytes(bytes: &[u8; 64]) -> Self {
        let mut seed = Self::zeroed();
        seed.0.copy_from_slice(bytes);
        seed
    }
}

/// Derives the BIP-39 seed (PBKDF2-HMAC-SHA512, 2048 rounds) from a vault
/// payload.
pub(crate) fn seed_from_vault_payload(payload: &[u8]) -> Result<SecretSeed, ErrorCode> {
    let (&size, rest) = payload.split_first().ok_or(ErrorCode::Payload)?;
    let size = usize::from(size);
    if !ENTROPY_SIZES.contains(&size) || rest.len() < size {
        return Err(ErrorCode::Payload);
    }
    let (entropy, passphrase) = rest.split_at(size);
    if passphrase.len() > MAX_PASSPHRASE_BYTES || std::str::from_utf8(passphrase).is_err() {
        return Err(ErrorCode::Payload);
    }

    let words = &*WORDS;
    let (indices, count) = word_indices(entropy);
    // The English list needs no NFKD normalization: every word is ASCII.
    let length = indices[..count]
        .iter()
        .map(|&index| words[usize::from(index)].len())
        .sum::<usize>()
        + count
        - 1;
    // Exact capacity, so the sentence is never reallocated (moved) while built.
    let mut sentence = Zeroizing::new(Vec::with_capacity(length));
    for (position, &index) in indices[..count].iter().enumerate() {
        if position > 0 {
            sentence.push(b' ');
        }
        sentence.extend_from_slice(words[usize::from(index)].as_bytes());
    }
    drop(indices);

    let mut salt = Zeroizing::new(Vec::with_capacity(8 + passphrase.len()));
    salt.extend_from_slice(b"mnemonic");
    salt.extend_from_slice(passphrase);

    let mut seed = SecretSeed::zeroed();
    pbkdf2_hmac::<Sha512>(&sentence, &salt, PBKDF2_ROUNDS, &mut seed.0[..]);
    Ok(seed)
}

/// Returns the 11-bit word indices for `entropy` (whose length is one of
/// [`ENTROPY_SIZES`]) and the number of words.
fn word_indices(entropy: &[u8]) -> (Zeroizing<[u16; MAX_WORDS]>, usize) {
    let mut checksum = Sha256::digest(entropy);
    let bits = entropy.len() * 8;
    let count = (bits + bits / 32) / 11;
    let mut indices = Zeroizing::new([0u16; MAX_WORDS]);
    for (word, slot) in indices[..count].iter_mut().enumerate() {
        let mut index = 0u16;
        for offset in 0..11 {
            let bit = word * 11 + offset;
            let value = if bit < bits {
                (entropy[bit / 8] >> (7 - bit % 8)) & 1
            } else {
                (checksum[0] >> (7 - (bit - bits))) & 1
            };
            index = (index << 1) | u16::from(value);
        }
        *slot = index;
    }
    checksum.as_mut_slice().zeroize();
    (indices, count)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(serde::Deserialize)]
    pub(crate) struct Vector {
        pub(crate) mnemonic: String,
        pub(crate) passphrase: String,
        pub(crate) payload_hex: String,
        pub(crate) seed_hex: String,
    }

    pub(crate) fn vectors() -> Vec<Vector> {
        serde_json::from_str(include_str!("../../test_vectors/bip39_vault_payload.json")).unwrap()
    }

    #[test]
    fn word_list_is_the_canonical_english_list() {
        assert_eq!(WORDS.len(), 2048);
        let mut unique = WORDS.clone();
        unique.sort_unstable();
        unique.dedup();
        assert_eq!(unique.len(), 2048);
        assert_eq!(
            hex::encode(Sha256::digest(WORD_LIST.as_bytes())),
            "2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda"
        );
    }

    #[test]
    fn shared_vectors_match_kotlin_payloads_and_reference_seeds() {
        let vectors = vectors();
        let mut sizes = std::collections::BTreeSet::new();
        for vector in &vectors {
            let payload = hex::decode(&vector.payload_hex).unwrap();
            sizes.insert(payload[0]);
            let seed = seed_from_vault_payload(&payload).unwrap();
            assert_eq!(
                hex::encode(seed.as_bytes()),
                vector.seed_hex,
                "{}",
                vector.mnemonic
            );
            // The sentence built from the indices is the reference mnemonic.
            let (indices, count) = word_indices(&payload[1..1 + usize::from(payload[0])]);
            let words = indices[..count]
                .iter()
                .map(|&i| WORDS[usize::from(i)])
                .collect::<Vec<_>>()
                .join(" ");
            assert_eq!(words, vector.mnemonic);
        }
        assert_eq!(sizes.into_iter().collect::<Vec<_>>(), [16, 20, 24, 28, 32]);
        assert!(vectors.iter().any(|v| !v.passphrase.is_ascii()));
    }

    #[test]
    fn malformed_payloads_are_rejected() {
        let good = hex::decode(&vectors()[0].payload_hex).unwrap();
        let mut bad_length = good.clone();
        bad_length[0] = 17;
        let truncated = good[..10].to_vec();
        let mut oversized = vec![16u8];
        oversized.extend_from_slice(&[0; 16]);
        oversized.extend_from_slice(&[b'a'; MAX_PASSPHRASE_BYTES + 1]);
        let mut not_utf8 = good[..17].to_vec();
        not_utf8.push(0xff);
        for payload in [
            vec![],
            vec![0u8],
            bad_length,
            truncated,
            oversized,
            not_utf8,
        ] {
            assert_eq!(
                seed_from_vault_payload(&payload).err(),
                Some(ErrorCode::Payload)
            );
        }
        let mut longest = vec![32u8];
        longest.extend_from_slice(&[0; 32]);
        longest.extend_from_slice(&[b'a'; MAX_PASSPHRASE_BYTES]);
        assert_eq!(longest.len(), MAX_PAYLOAD_BYTES);
        assert!(seed_from_vault_payload(&longest).is_ok());
    }
}
