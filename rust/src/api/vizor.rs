use std::sync::{LazyLock, Mutex};

use orchard::pczt::VerifyError;
use pczt::roles::{
    signer::{
        batch::{BatchSignRequest, BatchSignResponse},
        extract_orchard_spend_auth_signatures, Signer,
    },
    verifier::{OrchardError, Verifier},
};
use rand::{rand_core::UnwrapErr, rngs::SysRng};
use sha2::Digest;
use ur_registry::{
    traits::RegistryItem,
    zcash::{
        zcash_accounts::ZcashAccounts, zcash_batch_sig_result::ZcashBatchSigResult,
        zcash_sign_batch::ZcashSignBatch,
        zcash_unified_full_viewing_key::ZcashUnifiedFullViewingKey,
    },
};
use zcash_keys::{
    address::{Address, UnifiedAddress},
    keys::UnifiedSpendingKey,
};
use zcash_protocol::consensus::Network;
use zip32::{fingerprint::SeedFingerprint, AccountId};

#[derive(Debug)]
enum CompactSignError {
    Parse(pczt::roles::low_level_signer::OrchardParseError),
    Sign(String),
}

impl From<pczt::roles::low_level_signer::OrchardParseError> for CompactSignError {
    fn from(error: pczt::roles::low_level_signer::OrchardParseError) -> Self {
        Self::Parse(error)
    }
}

const MAX_BATCH_CBOR_BYTES: usize = 80 * 1024;
const MAX_BATCH_MESSAGES: usize = 40;
const MAX_BATCH_SIGNATURES: usize = 96;
// Smaller fountain fragments produce materially lower-density QR symbols that
// desktop webcams can focus on reliably. The extra frames are preferable to a
// single dense response that cannot be recognized.
const QR_FRAGMENT_LENGTH: usize = 120;

struct ScanSession {
    decoder: ur::Decoder,
}

static SCAN_SESSION: LazyLock<Mutex<Option<ScanSession>>> = LazyLock::new(|| Mutex::new(None));

#[derive(Debug, Clone)]
pub struct UrScanProgress {
    pub complete: bool,
    pub progress: u32,
    pub cbor: Option<Vec<u8>>,
}

#[derive(Debug, Clone)]
pub struct BatchReview {
    pub request_id_hex: String,
    pub transaction_count: u32,
    pub orchard_spend_count: u32,
    pub ironwood_spend_count: u32,
    pub visible_output_total_zat: u64,
    pub outputs: Vec<String>,
    pub request_digest: String,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct SignedBatch {
    pub request_id_hex: String,
    pub signature_count: u32,
    pub ur_parts: Vec<String>,
}

fn encode_ur_parts(cbor: &[u8], ur_type: &str) -> Result<Vec<String>, String> {
    let mut encoder = ur::Encoder::new(cbor, QR_FRAGMENT_LENGTH, ur_type)
        .map_err(|e| format!("UR encoder initialization failed: {e}"))?;
    let count = encoder.fragment_count();
    (0..count)
        .map(|_| {
            encoder
                .next_part()
                .map(|part| part.to_uppercase())
                .map_err(|e| format!("UR part encoding failed: {e}"))
        })
        .collect()
}

#[flutter_rust_bridge::frb(sync)]
pub fn reset_vizor_scan() {
    if let Ok(mut session) = SCAN_SESSION.lock() {
        *session = None;
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn receive_vizor_ur_part(part: String) -> Result<UrScanProgress, String> {
    let normalized = part.trim().to_lowercase();
    if !normalized.starts_with("ur:zcash-sign-batch/") {
        return Err("Expected a zcash-sign-batch QR from Vizor.".to_owned());
    }
    if let Ok((ur::ur::Kind::SinglePart, message)) = ur::decode(&normalized) {
        if message.len() > MAX_BATCH_CBOR_BYTES {
            return Err("Vizor signing request exceeds the 80 KiB safety limit.".to_owned());
        }
        return Ok(UrScanProgress {
            complete: true,
            progress: 100,
            cbor: Some(message),
        });
    }
    let mut guard = SCAN_SESSION
        .lock()
        .map_err(|_| "QR decoder state is unavailable".to_owned())?;
    let session = guard.get_or_insert_with(|| ScanSession {
        decoder: ur::Decoder::default(),
    });
    session
        .decoder
        .receive(&normalized)
        .map_err(|e| format!("Invalid animated QR part: {e}"))?;
    let progress = u32::from(session.decoder.progress());
    if !session.decoder.complete() {
        return Ok(UrScanProgress {
            complete: false,
            progress,
            cbor: None,
        });
    }
    let message = session
        .decoder
        .message()
        .map_err(|e| format!("Animated QR assembly failed: {e}"))?
        .ok_or_else(|| "Animated QR completed without a payload".to_owned())?;
    *guard = None;
    if message.len() > MAX_BATCH_CBOR_BYTES {
        return Err("Vizor signing request exceeds the 80 KiB safety limit.".to_owned());
    }
    Ok(UrScanProgress {
        complete: true,
        progress: 100,
        cbor: Some(message),
    })
}

fn decode_batch(cbor: Vec<u8>) -> Result<(ZcashSignBatch, BatchSignRequest), String> {
    if cbor.len() > MAX_BATCH_CBOR_BYTES {
        return Err("Vizor signing request exceeds the 80 KiB safety limit.".to_owned());
    }
    let envelope: ZcashSignBatch = cbor
        .try_into()
        .map_err(|e| format!("Invalid zcash-sign-batch envelope: {e:?}"))?;
    if envelope.get_request_id().is_empty() {
        return Err("Vizor signing request has no request id.".to_owned());
    }
    let request = BatchSignRequest::parse(envelope.get_data())
        .map_err(|e| format!("Invalid PCZT signing batch: {e:?}"))?;
    if request.pczts().is_empty() || request.pczts().len() > MAX_BATCH_MESSAGES {
        return Err("Vizor signing batch has an unsupported transaction count.".to_owned());
    }
    Ok((envelope, request))
}

/// Rejects transaction effects that the review screen cannot show.
///
/// The Orchard and Ironwood spend authorization signatures cover the shielded
/// sighash, which also commits to the transparent and Sapling bundles. Any
/// effect in those pools would therefore be authorized without being displayed.
fn reject_unreviewable_pools(pczt: &pczt::Pczt) -> Result<(), String> {
    if !pczt.transparent().inputs().is_empty() || !pczt.sapling().spends().is_empty() {
        return Err("This signer currently accepts Orchard and Ironwood spends only.".to_owned());
    }
    if !pczt.transparent().outputs().is_empty() {
        return Err(
            "This signer cannot display transparent outputs, so it refuses requests that contain them."
                .to_owned(),
        );
    }
    let sapling = pczt.sapling();
    if !sapling.outputs().is_empty() || *sapling.value_sum() != 0 {
        return Err(
            "This signer cannot display Sapling outputs, so it refuses requests that contain them."
                .to_owned(),
        );
    }
    Ok(())
}

/// Returns the indices of the actions whose spends this signer must authorize.
///
/// A spend needs a signature here if it has none yet and still carries its
/// spend authorization randomizer `alpha`. Vizor's compact batch view
/// (librustzcash `redact_pczt_for_batch_signer`) removes both the signature
/// and `alpha` from the dummy spends that the IO Finalizer already authorized,
/// and expects signatures for the remaining, real spends only. A dummy spend
/// cannot be signed without `alpha`, so it must be skipped rather than fail.
fn signable_action_indices(bundle: &orchard::pczt::Bundle) -> Vec<usize> {
    bundle
        .actions()
        .iter()
        .enumerate()
        .filter_map(|(index, action)| {
            let spend = action.spend();
            (spend.spend_auth_sig().is_none() && spend.alpha().is_some()).then_some(index)
        })
        .collect()
}

/// Counts the Orchard and Ironwood spends of `pczt` that this signer will sign.
fn signable_spend_counts(pczt: &pczt::Pczt) -> Result<(usize, usize), String> {
    let mut orchard = 0;
    let mut ironwood = 0;
    let mut verifier = Verifier::new(pczt.clone());
    if !pczt.orchard().actions().is_empty() {
        verifier = verifier
            .with_orchard::<String, _>(|bundle| {
                orchard = signable_action_indices(bundle).len();
                Ok(())
            })
            .map_err(|e| unverifiable_bundle("Orchard", e))?;
    }
    if !pczt.ironwood().actions().is_empty() {
        verifier
            .with_ironwood::<String, _>(|bundle| {
                ironwood = signable_action_indices(bundle).len();
                Ok(())
            })
            .map_err(|e| unverifiable_bundle("Ironwood", e))?;
    }
    Ok((orchard, ironwood))
}

/// An Orchard-protocol output whose value and recipient were checked against
/// the commitments that the spend authorization signature covers.
struct VerifiedOutput {
    value: u64,
    address: String,
}

/// Verifies every Orchard and Ironwood output of `pczt` before it is shown.
///
/// The signature commits to each action's `cmx` and `cv_net`, not to the
/// `value` and `user_address` metadata, so each displayed output must be
/// recomputed from `recipient`, `value`, `rseed` and `rcv`. Outputs missing
/// any of those fields are refused rather than shown as redacted.
fn verified_outputs(pczt: &pczt::Pczt) -> Result<Vec<VerifiedOutput>, String> {
    let mut outputs = Vec::new();
    let mut verifier = Verifier::new(pczt.clone());
    if !pczt.orchard().actions().is_empty() {
        verifier = verifier
            .with_orchard(|bundle| verify_bundle_outputs(bundle, &mut outputs))
            .map_err(|e| unverifiable_bundle("Orchard", e))?;
    }
    if !pczt.ironwood().actions().is_empty() {
        verifier
            .with_ironwood(|bundle| verify_bundle_outputs(bundle, &mut outputs))
            .map_err(|e| unverifiable_bundle("Ironwood", e))?;
    }
    Ok(outputs)
}

fn verify_bundle_outputs(
    bundle: &orchard::pczt::Bundle,
    outputs: &mut Vec<VerifiedOutput>,
) -> Result<(), OrchardError<String>> {
    for (index, action) in bundle.actions().iter().enumerate() {
        let output = verify_action_output(action)
            .map_err(|e| OrchardError::Custom(format!("output {} {e}", index + 1)))?;
        outputs.push(output);
    }
    Ok(())
}

fn verify_action_output(action: &orchard::pczt::Action) -> Result<VerifiedOutput, String> {
    let output = action.output();
    // Requires `recipient`, `value` and `rseed`, and recomputes `cmx` from them.
    output
        .verify_note_commitment(action.spend())
        .map_err(|e| describe_verify_error("note commitment", e))?;
    // Requires both note values and `rcv`, and recomputes `cv_net` from them.
    action
        .verify_cv_net()
        .map_err(|e| describe_verify_error("value commitment", e))?;
    let (Some(recipient), Some(value)) = (output.recipient(), output.value()) else {
        return Err("lacks its recipient or value".to_owned());
    };
    Ok(VerifiedOutput {
        value: value.inner(),
        address: display_address(output.user_address().as_deref(), recipient)?,
    })
}

/// Returns the address to display for a verified `recipient`.
///
/// A supplied `user_address` is shown only if it is a testnet unified address
/// whose Orchard receiver is the committed recipient (Ironwood shares that
/// receiver). Without one, the recipient itself is encoded for display.
fn display_address(
    user_address: Option<&str>,
    recipient: &orchard::Address,
) -> Result<String, String> {
    match user_address {
        Some(user_address) => match Address::decode(&Network::TestNetwork, user_address) {
            Some(Address::Unified(address)) if address.orchard() == Some(recipient) => {
                Ok(user_address.to_owned())
            }
            _ => Err(
                "has a user address that is not a testnet unified address for its committed recipient"
                    .to_owned(),
            ),
        },
        None => UnifiedAddress::from_receivers(Some(*recipient), None)
            .map(|address| address.encode(&Network::TestNetwork))
            .ok_or_else(|| "has a recipient that cannot be encoded".to_owned()),
    }
}

fn describe_verify_error(commitment: &str, error: VerifyError) -> String {
    match error {
        VerifyError::MissingRecipient
        | VerifyError::MissingValue
        | VerifyError::MissingRandomSeed
        | VerifyError::MissingValueCommitTrapdoor => {
            format!("lacks the data needed to verify its {commitment} ({error:?})")
        }
        _ => format!("does not match its {commitment} ({error:?})"),
    }
}

fn unverifiable_bundle(pool: &str, error: OrchardError<String>) -> String {
    match error {
        OrchardError::Custom(reason) => {
            format!("Refusing to sign: {pool} {reason}.")
        }
        error => format!("Refusing to sign: the {pool} bundle could not be verified ({error:?})."),
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn inspect_vizor_batch(cbor: Vec<u8>) -> Result<BatchReview, String> {
    let (envelope, request) = decode_batch(cbor.clone())?;
    let mut orchard_spends = 0usize;
    let mut ironwood_spends = 0usize;
    let mut visible_output_total = 0u64;
    let mut outputs = Vec::new();
    for pczt in request.pczts() {
        reject_unreviewable_pools(pczt)?;
        let (orchard, ironwood) = signable_spend_counts(pczt)?;
        orchard_spends += orchard;
        ironwood_spends += ironwood;
        for VerifiedOutput { value, address } in verified_outputs(pczt)? {
            outputs.push(format!("{value} zat → {address}"));
            visible_output_total = visible_output_total
                .checked_add(value)
                .ok_or_else(|| "Visible output total overflowed u64".to_owned())?;
        }
    }
    let signature_count = orchard_spends + ironwood_spends;
    if signature_count == 0 || signature_count > MAX_BATCH_SIGNATURES {
        return Err("Vizor signing batch has an unsupported signature count.".to_owned());
    }
    let warnings = vec![
        "Testnet only. Confirm the transaction details shown in Vizor before signing.".to_owned(),
    ];
    Ok(BatchReview {
        request_id_hex: hex::encode(envelope.get_request_id()),
        transaction_count: request.pczts().len() as u32,
        orchard_spend_count: orchard_spends as u32,
        ironwood_spend_count: ironwood_spends as u32,
        visible_output_total_zat: visible_output_total,
        outputs,
        request_digest: hex::encode(sha2::Sha256::digest(&cbor)),
        warnings,
    })
}

#[flutter_rust_bridge::frb(sync)]
pub fn sign_vizor_batch(
    cbor: Vec<u8>,
    seed: Vec<u8>,
    account_index: u32,
) -> Result<SignedBatch, String> {
    let seed = zeroize::Zeroizing::new(seed);
    if !(32..=252).contains(&seed.len()) {
        return Err("The wallet seed length is invalid.".to_owned());
    }
    // Re-run every policy check immediately before signing.
    inspect_vizor_batch(cbor.clone())?;
    let (envelope, request) = decode_batch(cbor)?;
    let account = AccountId::try_from(account_index)
        .map_err(|_| "The ZIP-32 account index is invalid.".to_owned())?;
    let usk = UnifiedSpendingKey::from_seed(&Network::TestNetwork, &seed, account)
        .map_err(|e| format!("Could not derive the testnet account key: {e}"))?;
    let ask = orchard::keys::SpendAuthorizingKey::from(usk.orchard());

    let mut all_signatures = Vec::with_capacity(request.pczts().len());
    for pczt in request.pczts().iter().cloned() {
        // The transported batch is intentionally compact and can omit spend FVKs.
        // Constructing the high-level signer still validates the PCZT structure and
        // gives us the canonical shielded sighash, but its Ironwood signing method
        // requires an FVK that the signature itself does not depend on. The crate's
        // low-level external-signer role is designed for this exact wire format.
        let sighash = Signer::new(pczt.clone())
            .map_err(|e| format!("PCZT failed signer validation: {e:?}"))?
            .shielded_sighash();
        let signed = pczt::roles::low_level_signer::Signer::new(pczt)
            .sign_orchard_with::<CompactSignError, _>(|_, bundle, _| {
                for index in signable_action_indices(bundle) {
                    bundle.actions_mut()[index]
                        .sign(sighash, &ask, UnwrapErr(SysRng))
                        .map_err(|e| {
                            CompactSignError::Sign(format!(
                                "Orchard spend {index} could not be signed: {e:?}"
                            ))
                        })?;
                }
                Ok(())
            })
            .and_then(|signer| {
                signer.sign_ironwood_with::<CompactSignError, _>(|_, bundle, _| {
                    for index in signable_action_indices(bundle) {
                        bundle.actions_mut()[index]
                            .sign(sighash, &ask, UnwrapErr(SysRng))
                            .map_err(|e| {
                                CompactSignError::Sign(format!(
                                    "Ironwood spend {index} could not be signed: {e:?}"
                                ))
                            })?;
                    }
                    Ok(())
                })
            })
            .map_err(|e| match e {
                CompactSignError::Parse(error) => {
                    format!("Compact PCZT could not be parsed for signing: {error:?}")
                }
                CompactSignError::Sign(error) => error,
            })?
            .finish();
        all_signatures.push(extract_orchard_spend_auth_signatures(&signed));
    }
    let signature_count = all_signatures.iter().map(Vec::len).sum::<usize>();
    let response = BatchSignResponse::new(all_signatures)
        .serialize()
        .map_err(|e| format!("Could not encode PCZT signatures: {e:?}"))?;
    let result = ZcashBatchSigResult::new(envelope.get_request_id().to_vec(), response, [0, 1, 0]);
    let result_cbor: Vec<u8> = result
        .try_into()
        .map_err(|e| format!("Could not encode signature result CBOR: {e:?}"))?;
    Ok(SignedBatch {
        request_id_hex: hex::encode(envelope.get_request_id()),
        signature_count: signature_count as u32,
        ur_parts: encode_ur_parts(
            &result_cbor,
            &ZcashBatchSigResult::get_registry_type().get_type(),
        )?,
    })
}

#[flutter_rust_bridge::frb(sync)]
pub fn export_testnet_account(
    seed: Vec<u8>,
    account_index: u32,
    name: String,
) -> Result<Vec<String>, String> {
    let seed = zeroize::Zeroizing::new(seed);
    let account = AccountId::try_from(account_index)
        .map_err(|_| "The ZIP-32 account index is invalid.".to_owned())?;
    let usk = UnifiedSpendingKey::from_seed(&Network::TestNetwork, &seed, account)
        .map_err(|e| format!("Could not derive the testnet account key: {e}"))?;
    let ufvk = usk
        .to_unified_full_viewing_key()
        .encode(&Network::TestNetwork);
    let fingerprint = SeedFingerprint::from_seed(&seed)
        .ok_or_else(|| "The wallet seed length is invalid for ZIP-32.".to_owned())?;
    let account =
        ZcashUnifiedFullViewingKey::new(ufvk, account_index, Some(name.trim().to_owned()));
    let accounts = ZcashAccounts::new(fingerprint.to_bytes().to_vec(), vec![account]);
    let cbor: Vec<u8> = accounts
        .try_into()
        .map_err(|e| format!("Could not encode account export CBOR: {e:?}"))?;
    encode_ur_parts(&cbor, &ZcashAccounts::get_registry_type().get_type())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode_parts(parts: &[String]) -> Vec<u8> {
        if parts.len() == 1 {
            return ur::decode(&parts[0]).unwrap().1;
        }
        let mut decoder = ur::Decoder::default();
        for part in parts {
            decoder.receive(&part.to_lowercase()).unwrap();
        }
        decoder.message().unwrap().unwrap()
    }

    #[test]
    fn exported_account_is_a_valid_testnet_zcash_accounts_ur() {
        let parts = export_testnet_account(vec![7; 64], 0, "Airgap phone".to_owned()).unwrap();
        let cbor = decode_parts(&parts);
        let accounts: ZcashAccounts = cbor.try_into().unwrap();
        assert_eq!(accounts.get_accounts().len(), 1);
        let account = &accounts.get_accounts()[0];
        assert_eq!(account.get_index(), 0);
        assert_eq!(account.get_name().as_deref(), Some("Airgap phone"));
        assert!(account.get_ufvk().starts_with("uviewtest"));
    }

    mod output_policy {
        use super::*;
        use crate::test_fixtures::{build_pczt_with, sign_batch_cbor, ExtraOutput, SEED};

        #[test]
        fn shielded_only_request_is_reviewed_and_signed() {
            let cbor = sign_batch_cbor(vec![build_pczt_with(ExtraOutput::None)]);
            let review = inspect_vizor_batch(cbor.clone()).unwrap();
            assert_eq!(review.transaction_count, 1);
            assert_eq!(review.orchard_spend_count, 0);
            assert_eq!(review.ironwood_spend_count, 1);

            // The response also carries the IO finalizer's padding-spend signature.
            let signed = sign_vizor_batch(cbor, SEED.to_vec(), 0).unwrap();
            assert!(signed.signature_count >= review.ironwood_spend_count);
        }

        #[test]
        fn transparent_output_is_rejected_before_review_and_signing() {
            let pczt = build_pczt_with(ExtraOutput::Transparent);
            assert_eq!(pczt.transparent().outputs().len(), 1);
            let cbor = sign_batch_cbor(vec![pczt]);

            let error = inspect_vizor_batch(cbor.clone()).unwrap_err();
            assert!(error.contains("transparent outputs"), "{error}");
            let error = sign_vizor_batch(cbor, SEED.to_vec(), 0).unwrap_err();
            assert!(error.contains("transparent outputs"), "{error}");
        }

        #[test]
        fn sapling_output_is_rejected_before_review_and_signing() {
            let pczt = build_pczt_with(ExtraOutput::Sapling);
            assert!(!pczt.sapling().outputs().is_empty());
            let cbor = sign_batch_cbor(vec![pczt]);

            let error = inspect_vizor_batch(cbor.clone()).unwrap_err();
            assert!(error.contains("Sapling outputs"), "{error}");
            let error = sign_vizor_batch(cbor, SEED.to_vec(), 0).unwrap_err();
            assert!(error.contains("Sapling outputs"), "{error}");
        }

        #[test]
        fn one_unshown_output_rejects_the_whole_batch() {
            let cbor = sign_batch_cbor(vec![
                build_pczt_with(ExtraOutput::None),
                build_pczt_with(ExtraOutput::Transparent),
            ]);
            assert!(inspect_vizor_batch(cbor.clone()).is_err());
            assert!(sign_vizor_batch(cbor, SEED.to_vec(), 0).is_err());
        }
    }

    #[test]
    fn scanner_rejects_unrelated_ur_types() {
        reset_vizor_scan();
        assert_eq!(
            receive_vizor_ur_part("ur:bytes/abcd".to_owned()).unwrap_err(),
            "Expected a zcash-sign-batch QR from Vizor."
        );
    }

    mod output_binding {
        use pczt::{roles::redactor::Redactor, Pczt};

        use super::*;
        use crate::test_fixtures::{
            build_pczt, change_address, own_user_address, payee_action_index, payee_user_address,
            set_user_address, sign_batch_cbor, spoof_payee_value, vizor_compact_view, CHANGE_VALUE,
            PAYMENT_VALUE, SEED,
        };

        /// Asserts that both review and signing refuse the request, and returns
        /// the review error.
        fn assert_refused(pczt: Pczt) -> String {
            let cbor = sign_batch_cbor(vec![pczt]);
            let review_error = inspect_vizor_batch(cbor.clone()).unwrap_err();
            let sign_error = sign_vizor_batch(cbor, SEED.to_vec(), 0).unwrap_err();
            assert_eq!(review_error, sign_error);
            review_error
        }

        fn redact_payee(
            pczt: Pczt,
            f: impl FnOnce(&mut pczt::roles::redactor::orchard::ActionRedactor<'_>),
        ) -> Pczt {
            let index = payee_action_index(&pczt);
            Redactor::new(pczt)
                .redact_ironwood_with(|mut bundle| {
                    bundle.redact_action(index, |mut action| f(&mut action));
                })
                .finish()
        }

        fn assert_honest_review(review: &BatchReview) {
            assert!(
                review
                    .outputs
                    .contains(&format!("{PAYMENT_VALUE} zat → {}", payee_user_address())),
                "{:?}",
                review.outputs
            );
            assert!(
                review
                    .outputs
                    .contains(&format!("{CHANGE_VALUE} zat → {}", change_address())),
                "{:?}",
                review.outputs
            );
            assert!(!review
                .outputs
                .iter()
                .any(|output| output.contains("redacted")));
            assert_eq!(
                review.visible_output_total_zat,
                PAYMENT_VALUE + CHANGE_VALUE
            );
        }

        #[test]
        fn honest_request_is_reviewed_and_signed() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            assert_honest_review(&inspect_vizor_batch(cbor.clone()).unwrap());
            assert!(sign_vizor_batch(cbor, SEED.to_vec(), 0).is_ok());
        }

        #[test]
        fn honest_compact_vizor_request_is_reviewed_and_signed() {
            let pczt = vizor_compact_view(build_pczt());
            let cbor = sign_batch_cbor(vec![pczt]);
            assert_honest_review(&inspect_vizor_batch(cbor.clone()).unwrap());
            assert!(sign_vizor_batch(cbor, SEED.to_vec(), 0).is_ok());
        }

        /// Vizor strips the signature and `alpha` of the dummy spend it
        /// already authorized; Zigner must sign only the real spend.
        #[test]
        fn compact_request_signs_only_the_real_spend() {
            let pczt = vizor_compact_view(build_pczt());
            assert!(pczt
                .ironwood()
                .actions()
                .iter()
                .all(|action| action.spend().spend_auth_sig().is_none()));
            let cbor = sign_batch_cbor(vec![pczt]);

            let review = inspect_vizor_batch(cbor.clone()).unwrap();
            assert_eq!(review.orchard_spend_count, 0);
            assert_eq!(review.ironwood_spend_count, 1);

            let signed = sign_vizor_batch(cbor, SEED.to_vec(), 0).unwrap();
            assert_eq!(signed.signature_count, 1);
        }

        #[test]
        fn spoofed_value_is_refused() {
            let error = assert_refused(spoof_payee_value(build_pczt(), PAYMENT_VALUE - 10_000));
            assert!(
                error.contains("does not match its note commitment"),
                "{error}"
            );
        }

        #[test]
        fn spoofed_user_address_is_refused() {
            let pczt = build_pczt();
            let index = payee_action_index(&pczt);
            let spoofed = set_user_address(pczt, index, own_user_address());
            let error = assert_refused(spoofed);
            assert!(error.contains("user address"), "{error}");
        }

        #[test]
        fn spoofed_user_address_is_refused_in_compact_view() {
            let pczt = build_pczt();
            let index = payee_action_index(&pczt);
            let spoofed = vizor_compact_view(set_user_address(pczt, index, own_user_address()));
            let error = assert_refused(spoofed);
            assert!(error.contains("user address"), "{error}");
        }

        #[test]
        fn non_address_user_address_is_refused() {
            let pczt = build_pczt();
            let index = payee_action_index(&pczt);
            let error = assert_refused(set_user_address(pczt, index, "Alice".to_owned()));
            assert!(error.contains("user address"), "{error}");
        }

        #[test]
        fn missing_rseed_is_refused() {
            let error = assert_refused(redact_payee(build_pczt(), |a| a.clear_output_rseed()));
            assert!(error.contains("MissingRandomSeed"), "{error}");
        }

        #[test]
        fn missing_recipient_is_refused() {
            let error = assert_refused(redact_payee(build_pczt(), |a| a.clear_output_recipient()));
            assert!(error.contains("MissingRecipient"), "{error}");
        }

        #[test]
        fn missing_value_is_refused() {
            let error = assert_refused(redact_payee(build_pczt(), |a| a.clear_output_value()));
            assert!(error.contains("MissingValue"), "{error}");
        }

        #[test]
        fn missing_rcv_is_refused() {
            let error = assert_refused(redact_payee(build_pczt(), |a| a.clear_rcv()));
            assert!(error.contains("MissingValueCommitTrapdoor"), "{error}");
        }
    }
}
