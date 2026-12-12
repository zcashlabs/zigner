//! Test-only builders for Vizor `zcash-sign-batch` requests.
//!
//! The PCZTs are built with the same transaction builder and PCZT roles that
//! wallets use, so the tests exercise real Orchard-protocol actions rather than
//! hand-assembled bytes.

use std::convert::Infallible;

use orchard::{
    keys::{FullViewingKey, Scope, SpendingKey},
    note::{ExtractedNoteCommitment, NoteVersion, RandomSeed, Rho},
    tree::{MerkleHashOrchard, MerklePath},
    value::NoteValue,
};
use pczt::{
    roles::{
        creator::Creator, io_finalizer::IoFinalizer, redactor::Redactor,
        signer::batch::BatchSignRequest, updater::Updater,
    },
    Pczt,
};
use rand::{rand_core::UnwrapErr, rngs::SysRng};
use transparent::address::TransparentAddress;
use ur_registry::zcash::zcash_sign_batch::ZcashSignBatch;
use zcash_keys::{address::UnifiedAddress, keys::UnifiedSpendingKey};
use zcash_primitives::transaction::{
    builder::{BuildConfig, Builder, BundlePadding, PcztResult},
    fees::fixed,
};
use zcash_protocol::{consensus::Network, memo::MemoBytes, value::Zatoshis};
use zip32::AccountId;

/// The seed whose account-0 Orchard key owns the spent note: the BIP-39 seed of
/// the public test mnemonic `abandon … about` with passphrase `TREZOR`, the
/// phrase the device integration test imports. Never use it for funds.
pub(crate) const SEED: [u8; 64] = hex_literal(
    "c55257c360c07c72029aebc1b53c05ed0362ada38ead3e3e9efa3708e53495531f09a6987599d18264c1e1c92f2cf141630c7a3c4ab7c81b2f001698e7463b04",
);

/// The vault payload (`SeedMaterial.pack`) whose seed is [`SEED`].
pub(crate) fn fixture_payload_hex() -> String {
    "10000000000000000000000000000000005452455a4f52".to_owned()
}

const fn hex_literal(hex: &str) -> [u8; 64] {
    const fn nibble(c: u8) -> u8 {
        match c {
            b'0'..=b'9' => c - b'0',
            b'a'..=b'f' => c - b'a' + 10,
            _ => panic!("lowercase hex only"),
        }
    }
    let bytes = hex.as_bytes();
    assert!(bytes.len() == 128);
    let mut out = [0u8; 64];
    let mut i = 0;
    while i < 64 {
        out[i] = nibble(bytes[2 * i]) << 4 | nibble(bytes[2 * i + 1]);
        i += 1;
    }
    out
}
/// A testnet height at which NU6.3 (v6 transactions) is active.
const TARGET_HEIGHT: u32 = 4_200_000;
const NOTE_VALUE: u64 = 1_000_000;
pub(crate) const PAYMENT_VALUE: u64 = 250_000;
pub(crate) const CHANGE_VALUE: u64 = NOTE_VALUE - PAYMENT_VALUE - FEE;
pub(crate) const FEE: u64 = 10_000;
const EXTRA_OUTPUT_VALUE: u64 = 50_000;

/// An extra output to add to the fixture transaction.
#[derive(Clone, Copy)]
pub(crate) enum ExtraOutput {
    None,
    /// A pool a coordinator could attach an output to without Zigner showing it.
    Transparent,
    /// Likewise.
    Sapling,
    /// A zero-value Ironwood output to the payee, which moves no funds.
    ZeroValue,
}

pub(crate) fn account_fvk() -> FullViewingKey {
    let usk = UnifiedSpendingKey::from_seed(&Network::TestNetwork, &SEED, AccountId::ZERO)
        .expect("test seed derives a USK");
    FullViewingKey::from(usk.orchard())
}

fn encode_testnet(address: orchard::Address) -> String {
    UnifiedAddress::from_receivers(Some(address), None)
        .expect("an Orchard receiver forms a unified address")
        .encode(&Network::TestNetwork)
}

/// An account of another wallet: the payee's.
pub(crate) fn foreign_fvk() -> FullViewingKey {
    let sk = SpendingKey::from_bytes([1; 32]).expect("valid Orchard spending key");
    FullViewingKey::from(&sk)
}

/// Account 1 of [`SEED`]: the same seed, but not the account Zigner signs for.
pub(crate) fn other_account_fvk() -> FullViewingKey {
    let usk = UnifiedSpendingKey::from_seed(
        &Network::TestNetwork,
        &SEED,
        AccountId::try_from(1).unwrap(),
    )
    .expect("test seed derives a USK");
    FullViewingKey::from(usk.orchard())
}

fn payee_address() -> orchard::Address {
    foreign_fvk().address_at(0u32, Scope::External)
}

/// The testnet unified address the wallet shows for the payee.
pub(crate) fn payee_user_address() -> String {
    encode_testnet(payee_address())
}

/// The victim's own external address, which an attacker could claim to pay.
pub(crate) fn own_user_address() -> String {
    encode_testnet(account_fvk().address_at(0u32, Scope::External))
}

/// The testnet unified address for the account's internal (change) receiver.
pub(crate) fn change_address() -> String {
    encode_testnet(account_fvk().address_at(0u32, Scope::Internal))
}

/// Builds an IO-finalized PCZT that spends one account-0 note in the Ironwood
/// pool to an Ironwood payee and change. The payee output carries a
/// `user_address`, as wallets set for external recipients; change does not.
///
/// Ironwood is used because NU6.3 disables cross-address transfers in the
/// Orchard pool; Zigner reviews and signs both pools identically.
pub(crate) fn build_pczt() -> Pczt {
    build_pczt_with(ExtraOutput::None)
}

/// Like [`build_pczt`], plus an optional output in another pool, funded from
/// change.
pub(crate) fn build_pczt_with(extra: ExtraOutput) -> Pczt {
    build(extra, payee_address(), MemoBytes::empty())
}

/// Like [`build_pczt`], with `memo` on the payment.
pub(crate) fn build_pczt_with_memo(memo: MemoBytes) -> Pczt {
    build(ExtraOutput::None, payee_address(), memo)
}

/// Like [`build_pczt`], but the payment goes to `payee` (which carries a
/// matching `user_address`).
pub(crate) fn build_pczt_paying(payee: orchard::Address) -> Pczt {
    build(ExtraOutput::None, payee, MemoBytes::empty())
}

fn build(extra: ExtraOutput, payee: orchard::Address, memo: MemoBytes) -> Pczt {
    let fvk = account_fvk();
    let rho = Rho::from_bytes(&[0; 32]).unwrap();
    let rseed = RandomSeed::from_bytes([42; 32], &rho).unwrap();
    let note = orchard::Note::from_parts(
        fvk.address_at(0u32, Scope::External),
        NoteValue::from_raw(NOTE_VALUE),
        rho,
        rseed,
        NoteVersion::V3,
    )
    .unwrap();
    let cmx = ExtractedNoteCommitment::from(note.commitment());
    let merkle_path = MerklePath::from_parts(0, [MerkleHashOrchard::from_cmx(&cmx); 32]);
    let anchor = merkle_path.root(cmx);

    let mut builder = Builder::new(
        Network::TestNetwork,
        TARGET_HEIGHT.into(),
        BuildConfig::Standard {
            sapling_anchor: matches!(extra, ExtraOutput::Sapling).then(sapling::Anchor::empty_tree),
            orchard_anchor: None,
            ironwood_anchor: Some(anchor),
            orchard_padding: BundlePadding::DEFAULT,
            ironwood_padding: BundlePadding::DEFAULT,
        },
    );
    builder
        .add_ironwood_spend::<Infallible>(fvk.clone(), note, merkle_path)
        .unwrap();
    builder
        .add_ironwood_output::<Infallible>(
            None,
            payee,
            Zatoshis::const_from_u64(PAYMENT_VALUE),
            memo,
        )
        .unwrap();
    let extra_value = match extra {
        ExtraOutput::None => 0,
        ExtraOutput::ZeroValue => {
            builder
                .add_ironwood_output::<Infallible>(
                    None,
                    payee_address(),
                    Zatoshis::ZERO,
                    MemoBytes::empty(),
                )
                .unwrap();
            0
        }
        ExtraOutput::Transparent => {
            builder
                .add_transparent_output(
                    &TransparentAddress::PublicKeyHash([0x42; 20]),
                    Zatoshis::const_from_u64(EXTRA_OUTPUT_VALUE),
                )
                .unwrap();
            EXTRA_OUTPUT_VALUE
        }
        ExtraOutput::Sapling => {
            let (_, address) = sapling::zip32::ExtendedSpendingKey::master(&[9; 32])
                .to_diversifiable_full_viewing_key()
                .default_address();
            builder
                .add_sapling_output::<Infallible>(
                    None,
                    address,
                    Zatoshis::const_from_u64(EXTRA_OUTPUT_VALUE),
                    MemoBytes::empty(),
                )
                .unwrap();
            EXTRA_OUTPUT_VALUE
        }
    };
    builder
        .add_ironwood_output::<Infallible>(
            None,
            fvk.address_at(0u32, Scope::Internal),
            Zatoshis::const_from_u64(CHANGE_VALUE - extra_value),
            MemoBytes::empty(),
        )
        .unwrap();

    let PcztResult { pczt_parts, .. } = builder
        .build_for_pczt(
            UnwrapErr(SysRng),
            &fixed::FeeRule::non_standard(Zatoshis::const_from_u64(FEE)),
        )
        .unwrap();
    let pczt = Creator::build_from_parts(pczt_parts).expect("v6 PCZT");
    let pczt = IoFinalizer::new(pczt).finalize_io().unwrap();
    let index = payee_action_index(&pczt);
    set_user_address(pczt, index, encode_testnet(payee))
}

/// The value an Orchard→Ironwood migration moves: the note minus the fee.
pub(crate) const MIGRATED_VALUE: u64 = NOTE_VALUE - FEE;

/// Builds an IO-finalized migration, as Vizor's batches make: one account-0
/// note spent in the Orchard pool, all of it (less the fee) paid to
/// `recipient` in the Ironwood pool. The Orchard bundle is padded with a
/// dummy action, whose zero-value output pays the dummy's own address.
pub(crate) fn build_migration_pczt(recipient: orchard::Address) -> Pczt {
    let fvk = account_fvk();
    let rho = Rho::from_bytes(&[1; 32]).unwrap();
    let rseed = (0u8..=255)
        .find_map(|b| RandomSeed::from_bytes([b; 32], &rho).into_option())
        .unwrap();
    let note = orchard::Note::from_parts(
        fvk.address_at(0u32, Scope::External),
        NoteValue::from_raw(NOTE_VALUE),
        rho,
        rseed,
        NoteVersion::V2,
    )
    .unwrap();
    let cmx = ExtractedNoteCommitment::from(note.commitment());
    let merkle_path = MerklePath::from_parts(0, [MerkleHashOrchard::from_cmx(&cmx); 32]);
    let anchor = merkle_path.root(cmx);
    let mut builder = Builder::new(
        Network::TestNetwork,
        TARGET_HEIGHT.into(),
        BuildConfig::Standard {
            sapling_anchor: None,
            orchard_anchor: Some(anchor),
            ironwood_anchor: Some(orchard::Anchor::empty_tree()),
            orchard_padding: BundlePadding::DEFAULT,
            ironwood_padding: BundlePadding::DEFAULT,
        },
    );
    builder
        .add_orchard_spend::<Infallible>(fvk, note, merkle_path)
        .unwrap();
    builder
        .add_ironwood_output::<Infallible>(
            None,
            recipient,
            Zatoshis::const_from_u64(MIGRATED_VALUE),
            MemoBytes::empty(),
        )
        .unwrap();
    let PcztResult { pczt_parts, .. } = builder
        .build_for_pczt(
            UnwrapErr(SysRng),
            &fixed::FeeRule::non_standard(Zatoshis::const_from_u64(FEE)),
        )
        .unwrap();
    let pczt = Creator::build_from_parts(pczt_parts).expect("v6 PCZT");
    IoFinalizer::new(pczt).finalize_io().unwrap()
}

/// Returns the index of the Ironwood action that pays the payee.
pub(crate) fn payee_action_index(pczt: &Pczt) -> usize {
    action_paying(pczt, PAYMENT_VALUE)
}

fn action_paying(pczt: &Pczt, value: u64) -> usize {
    pczt.ironwood()
        .actions()
        .iter()
        .position(|action| *action.output().value() == Some(value))
        .expect("an Ironwood action pays this value")
}

/// Sets an Ironwood action's `user_address`, as any Updater may.
pub(crate) fn set_user_address(pczt: Pczt, index: usize, user_address: String) -> Pczt {
    Updater::new(pczt)
        .update_ironwood_with(|mut updater| {
            updater.update_action_with(index, |mut action| {
                action.set_output_user_address(user_address);
                Ok(())
            })
        })
        .unwrap()
        .finish()
}

/// Applies the compact batch-signer view that Vizor sends (librustzcash's
/// `redact_pczt_for_batch_signer`): spend FVKs, witnesses, proof, binding key
/// and anchor are removed, and `cv_net` / `cmx` are compacted so the receiver
/// must recompute them from `recipient`, `value`, `rseed` and `rcv`.
///
/// Like Vizor, the dummy spends that the IO Finalizer already signed lose both
/// their signature and `alpha`; only the real spend keeps `alpha` for the
/// signer (see Vizor's `batch_redaction_elides_verified_fields_and_signs_identically`).
pub(crate) fn vizor_compact_view(pczt: Pczt) -> Pczt {
    use pczt::roles::redactor::orchard::OrchardRedactor;

    fn signed_indices(bundle: &pczt::orchard::Bundle) -> Vec<usize> {
        bundle
            .actions()
            .iter()
            .enumerate()
            .filter_map(|(index, action)| {
                action.spend().spend_auth_sig().is_some().then_some(index)
            })
            .collect()
    }

    fn compact(mut bundle: OrchardRedactor<'_>, preauthorized: &[usize]) {
        bundle.clear_zkproof();
        bundle.clear_bsk();
        bundle.redact_actions(|mut action| {
            action.clear_spend_witness();
            action.clear_spend_fvk();
        });
        for &index in preauthorized {
            bundle.redact_action(index, |mut action| {
                action.clear_spend_auth_sig();
                action.clear_spend_alpha();
            });
        }
        bundle.compact_resolvable_fields();
        bundle.clear_anchor();
    }

    let orchard = signed_indices(pczt.orchard());
    let ironwood = signed_indices(pczt.ironwood());
    Redactor::new(pczt)
        .redact_orchard_with(|bundle| compact(bundle, &orchard))
        .redact_ironwood_with(|bundle| compact(bundle, &ironwood))
        .finish()
}

/// Rewrites the payee output's `value` field in the serialized PCZT while
/// keeping its `cmx` and `cv_net`, which is what a malicious coordinator would
/// send. The PCZT role APIs deliberately offer no setter for this field.
pub(crate) fn spoof_payee_value(pczt: Pczt, spoofed: u64) -> Pczt {
    let original = postcard_option_u64(PAYMENT_VALUE);
    let replacement = postcard_option_u64(spoofed);
    assert_eq!(
        original.len(),
        replacement.len(),
        "keep the encoding length"
    );

    let mut bytes = pczt.serialize().unwrap();
    let positions = bytes
        .windows(original.len())
        .enumerate()
        .filter(|(_, window)| *window == original.as_slice())
        .map(|(position, _)| position)
        .collect::<Vec<_>>();
    assert_eq!(positions.len(), 1, "the payee value must be unambiguous");
    bytes[positions[0]..positions[0] + original.len()].copy_from_slice(&replacement);
    let spoofed_pczt = Pczt::parse(&bytes).unwrap();
    let payee = &spoofed_pczt.ironwood().actions()[action_paying(&spoofed_pczt, spoofed)];
    assert!(payee.output().cmx().is_some(), "cmx must stay committed");
    spoofed_pczt
}

/// Flips one byte of the payee output's `enc_ciphertext` in the serialized
/// PCZT, keeping its note and commitments: the payee could not decrypt the
/// note, and the memo it held is unknown. No PCZT role can set this field.
pub(crate) fn tamper_payee_ciphertext(pczt: Pczt) -> Pczt {
    let index = payee_action_index(&pczt);
    let original = pczt.ironwood().actions()[index]
        .output()
        .enc_ciphertext()
        .clone()
        .into_encrypted()
        .expect("an uncompacted PCZT carries the ciphertext");
    let mut bytes = pczt.serialize().unwrap();
    let positions = bytes
        .windows(original.len())
        .enumerate()
        .filter(|(_, window)| *window == original.as_slice())
        .map(|(position, _)| position)
        .collect::<Vec<_>>();
    assert_eq!(
        positions.len(),
        1,
        "the payee ciphertext must be unambiguous"
    );
    // Inside the memo part of the note plaintext.
    bytes[positions[0] + 200] ^= 0x01;
    Pczt::parse(&bytes).unwrap()
}

/// Rewrites the Ironwood bundle's declared `value_sum` (the fixture's fee,
/// positive) in the serialized PCZT, keeping every note and commitment.
/// The PCZT role APIs deliberately offer no setter for this field.
pub(crate) fn spoof_ironwood_value_sum(magnitude: u64, negative: bool) -> Pczt {
    let mut original = postcard_varint(FEE);
    original.push(0);
    let mut replacement = postcard_varint(magnitude);
    replacement.push(u8::from(negative));
    assert_eq!(
        original.len(),
        replacement.len(),
        "keep the encoding length"
    );
    // The pattern is short; rebuild until it occurs exactly once (the random
    // parts of a PCZT rarely contain it).
    for _ in 0..16 {
        let mut bytes = build_pczt().serialize().unwrap();
        let positions = bytes
            .windows(original.len())
            .enumerate()
            .filter(|(_, window)| *window == original.as_slice())
            .map(|(position, _)| position)
            .collect::<Vec<_>>();
        if let [position] = positions[..] {
            bytes[position..position + original.len()].copy_from_slice(&replacement);
            let spoofed = Pczt::parse(&bytes).unwrap();
            assert_eq!(*spoofed.ironwood().value_sum(), (magnitude, negative));
            return spoofed;
        }
    }
    panic!("the value sum encoding was never unambiguous");
}

/// Postcard encodes `Some(u64)` as a 0x01 tag followed by a LEB128 varint.
fn postcard_option_u64(value: u64) -> Vec<u8> {
    let mut bytes = vec![0x01];
    bytes.extend(postcard_varint(value));
    bytes
}

/// Postcard encodes a `u64` as a LEB128 varint.
fn postcard_varint(mut value: u64) -> Vec<u8> {
    let mut bytes = Vec::new();
    loop {
        let byte = (value & 0x7f) as u8;
        value >>= 7;
        if value == 0 {
            bytes.push(byte);
            return bytes;
        }
        bytes.push(byte | 0x80);
    }
}

/// Wraps PCZTs in the `zcash-sign-batch` CBOR envelope that Vizor displays.
pub(crate) fn sign_batch_cbor(pczts: Vec<Pczt>) -> Vec<u8> {
    sign_batch_cbor_with_id(pczts, vec![0xab; 16])
}

/// Like [`sign_batch_cbor`], with a chosen request id.
pub(crate) fn sign_batch_cbor_with_id(pczts: Vec<Pczt>, request_id: Vec<u8>) -> Vec<u8> {
    let data = BatchSignRequest::new(pczts).serialize().unwrap();
    ZcashSignBatch::new(request_id, data).try_into().unwrap()
}

/// Replaces the IO Finalizer's padding-spend signature with other bytes in the
/// serialized PCZT, as a coordinator could.
pub(crate) fn replace_preauthorized_signature(pczt: Pczt, replacement: [u8; 64]) -> Pczt {
    let original = pczt
        .ironwood()
        .actions()
        .iter()
        .find_map(|action| *action.spend().spend_auth_sig())
        .expect("the IO finalizer pre-signs the padding spend");
    let mut bytes = pczt.serialize().unwrap();
    let positions = bytes
        .windows(64)
        .enumerate()
        .filter(|(_, window)| *window == original.as_slice())
        .map(|(position, _)| position)
        .collect::<Vec<_>>();
    assert_eq!(positions.len(), 1, "the signature must be unambiguous");
    bytes[positions[0]..positions[0] + 64].copy_from_slice(&replacement);
    Pczt::parse(&bytes).unwrap()
}
