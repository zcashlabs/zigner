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
use zcash_protocol::{consensus::Network, value::MAX_MONEY};
use zeroize::Zeroizing;
use zip32::{fingerprint::SeedFingerprint, AccountId};

use crate::bip39_seed::{seed_from_vault_payload, SecretSeed};
use crate::error_code::ErrorCode;
use crate::secure_thread;

/// Signing failures. Their details never leave the secret path.
#[derive(Debug)]
enum CompactSignError {
    Parse,
    Sign,
}

impl From<pczt::roles::low_level_signer::OrchardParseError> for CompactSignError {
    fn from(_: pczt::roles::low_level_signer::OrchardParseError) -> Self {
        Self::Parse
    }
}

pub(crate) const MAX_BATCH_CBOR_BYTES: usize = 80 * 1024;
const MAX_BATCH_MESSAGES: usize = 40;
const MAX_BATCH_SIGNATURES: usize = 96;
const MAX_REQUEST_ID_BYTES: usize = 255;
/// The most QR parts any response may have. Checked at review (with the real
/// encoder) so that a reviewed request can never fail this after signing.
pub(crate) const MAX_UR_PARTS: usize = 2048;
/// The account name in the exported `zcash-accounts` UR.
const ACCOUNT_NAME: &str = "Zigner";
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

/// One output that moves funds, verified against its commitments.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReviewedOutput {
    /// The transaction in the batch that holds this output, counted from 1.
    pub transaction: u32,
    /// Whether the output is in the Ironwood pool (otherwise Orchard).
    pub ironwood: bool,
    pub value_zat: u64,
    pub address: String,
}

#[derive(Debug, Clone)]
pub struct BatchReview {
    pub request_id_hex: String,
    pub transaction_count: u32,
    pub orchard_spend_count: u32,
    pub ironwood_spend_count: u32,
    /// The sum of every output's value, change included.
    pub visible_output_total_zat: u64,
    /// The fee the whole batch pays, as the signatures commit to it.
    pub fee_zat: u64,
    /// Every non-zero output, in request order.
    pub outputs: Vec<ReviewedOutput>,
    /// Zero-value outputs (padding and self-paired actions), which move no
    /// funds and are not listed.
    pub hidden_zero_value_outputs: u32,
    pub request_digest: String,
    pub warnings: Vec<String>,
}

/// A signed batch response. Not exposed to Dart through FRB: it is produced
/// only by the JNI signing path and returned to Kotlin.
#[derive(Debug, Clone)]
pub(crate) struct SignedBatch {
    pub(crate) request_id_hex: String,
    pub(crate) signature_count: u32,
    pub(crate) ur_parts: Vec<String>,
}

fn encode_ur_parts(cbor: &[u8], ur_type: &str) -> Result<Vec<String>, ErrorCode> {
    let mut encoder =
        ur::Encoder::new(cbor, QR_FRAGMENT_LENGTH, ur_type).map_err(|_| ErrorCode::Internal)?;
    let count = encoder.fragment_count();
    if count > MAX_UR_PARTS {
        return Err(ErrorCode::Internal);
    }
    (0..count)
        .map(|_| {
            encoder
                .next_part()
                .map(|part| part.to_uppercase())
                .map_err(|_| ErrorCode::Internal)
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
    if envelope.get_request_id().len() > MAX_REQUEST_ID_BYTES {
        return Err("Vizor signing request id is too long.".to_owned());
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

/// The signatures one transaction of a batch will carry after signing.
struct SpendPlan {
    /// Orchard spends this signer signs.
    orchard: usize,
    /// Ironwood spends this signer signs.
    ironwood: usize,
    /// Every action that will carry a signature after signing: those that
    /// already have one plus those this signer signs, in the order the
    /// signature extractor returns them (Orchard, then Ironwood, by index).
    returned: Vec<(orchard::ValuePool, usize)>,
}

/// Plans the Orchard and Ironwood signatures for `pczt`.
fn spend_plan(pczt: &pczt::Pczt) -> Result<SpendPlan, String> {
    fn plan_bundle(
        bundle: &orchard::pczt::Bundle,
        pool: orchard::ValuePool,
        returned: &mut Vec<(orchard::ValuePool, usize)>,
    ) -> usize {
        let signable = signable_action_indices(bundle);
        for (index, action) in bundle.actions().iter().enumerate() {
            if action.spend().spend_auth_sig().is_some() || signable.contains(&index) {
                returned.push((pool, index));
            }
        }
        signable.len()
    }

    let mut plan = SpendPlan {
        orchard: 0,
        ironwood: 0,
        returned: Vec::new(),
    };
    let mut verifier = Verifier::new(pczt.clone());
    if !pczt.orchard().actions().is_empty() {
        verifier = verifier
            .with_orchard::<String, _>(|bundle| {
                plan.orchard = plan_bundle(bundle, orchard::ValuePool::Orchard, &mut plan.returned);
                Ok(())
            })
            .map_err(|e| unverifiable_bundle("Orchard", e))?;
    }
    if !pczt.ironwood().actions().is_empty() {
        verifier
            .with_ironwood::<String, _>(|bundle| {
                plan.ironwood =
                    plan_bundle(bundle, orchard::ValuePool::Ironwood, &mut plan.returned);
                Ok(())
            })
            .map_err(|e| unverifiable_bundle("Ironwood", e))?;
    }
    Ok(plan)
}

/// Encodes the signature result CBOR exactly as the signer returns it.
fn batch_result_cbor(
    request_id: &[u8],
    signatures: Vec<Vec<pczt::roles::signer::SpendAuthSignature>>,
) -> Result<Vec<u8>, ErrorCode> {
    let response = BatchSignResponse::new(signatures)
        .serialize()
        .map_err(|_| ErrorCode::Internal)?;
    ZcashBatchSigResult::new(request_id.to_vec(), response, [0, 1, 0])
        .try_into()
        .map_err(|_| ErrorCode::Internal)
}

/// Returns the number of QR parts of the response for `returned` signature
/// entries, using the real encoder with placeholder signatures of the same
/// length, so the prediction is exact.
fn response_fragments(
    returned: &[Vec<(orchard::ValuePool, usize)>],
    request_id: &[u8],
) -> Result<usize, ErrorCode> {
    let placeholders = returned
        .iter()
        .map(|entries| {
            entries
                .iter()
                .map(|&(pool, index)| {
                    pczt::roles::signer::SpendAuthSignature::from_parts(pool, index, [0; 64])
                })
                .collect()
        })
        .collect();
    let cbor = batch_result_cbor(request_id, placeholders)?;
    let ur_type = ZcashBatchSigResult::get_registry_type().get_type();
    ur::Encoder::new(&cbor, QR_FRAGMENT_LENGTH, &ur_type)
        .map(|encoder| encoder.fragment_count())
        .map_err(|_| ErrorCode::Internal)
}

fn check_response_size(
    returned: &[Vec<(orchard::ValuePool, usize)>],
    request_id: &[u8],
    limit: usize,
) -> Result<(), String> {
    match response_fragments(returned, request_id) {
        Ok(parts) if parts <= limit => Ok(()),
        _ => Err("The signed response for this request would be too large to show.".to_owned()),
    }
}

/// An Orchard-protocol output whose value and recipient were checked against
/// the commitments that the spend authorization signature covers.
struct VerifiedOutput {
    ironwood: bool,
    value: u64,
    address: String,
}

/// The verified outputs of one transaction and the fee it pays.
struct VerifiedTransaction {
    outputs: Vec<VerifiedOutput>,
    fee: u64,
}

/// Verifies every Orchard and Ironwood output of `pczt` before it is shown,
/// and computes the fee from the verified note values.
///
/// The signature commits to each action's `cmx` and `cv_net`, not to the
/// `value` and `user_address` metadata, so each displayed output must be
/// recomputed from `recipient`, `value`, `rseed` and `rcv`. Outputs missing
/// any of those fields are refused rather than shown as redacted.
///
/// The fee is what the transaction's value balances leave the shielded pools
/// with. Each bundle's balance is recomputed from its verified spend and
/// output values and must equal the bundle's declared `value_sum`, which is
/// the value balance the sighash commits to; so the fee shown is the fee signed.
fn verify_transaction(pczt: &pczt::Pczt) -> Result<VerifiedTransaction, String> {
    let mut outputs = Vec::new();
    let mut orchard_balance = 0i128;
    let mut ironwood_balance = 0i128;
    let mut verifier = Verifier::new(pczt.clone());
    if pczt.orchard().actions().is_empty() {
        require_empty_balance(pczt.orchard().value_sum(), "Orchard")?;
    } else {
        verifier = verifier
            .with_orchard(|bundle| {
                orchard_balance = verify_bundle(bundle, false, &mut outputs)?;
                Ok(())
            })
            .map_err(|e| unverifiable_bundle("Orchard", e))?;
    }
    if pczt.ironwood().actions().is_empty() {
        require_empty_balance(pczt.ironwood().value_sum(), "Ironwood")?;
    } else {
        verifier
            .with_ironwood(|bundle| {
                ironwood_balance = verify_bundle(bundle, true, &mut outputs)?;
                Ok(())
            })
            .map_err(|e| unverifiable_bundle("Ironwood", e))?;
    }
    Ok(VerifiedTransaction {
        outputs,
        fee: fee_from_balances(orchard_balance, ironwood_balance)?,
    })
}

const AMOUNTS_DO_NOT_ADD_UP: &str = "Refusing to sign: the amounts in this request do not add up.";

/// A bundle without actions must not declare a value balance.
fn require_empty_balance(value_sum: &(u64, bool), pool: &str) -> Result<(), String> {
    if value_sum.0 == 0 {
        Ok(())
    } else {
        Err(format!(
            "Refusing to sign: the empty {pool} bundle declares a value balance."
        ))
    }
}

/// Returns the fee paid by a transaction whose only non-empty pools have these
/// value balances. Transparent and Sapling are refused before this point, so
/// they contribute nothing.
fn fee_from_balances(orchard: i128, ironwood: i128) -> Result<u64, String> {
    orchard
        .checked_add(ironwood)
        .and_then(|fee| u64::try_from(fee).ok())
        .filter(|fee| *fee <= MAX_MONEY)
        .ok_or_else(|| AMOUNTS_DO_NOT_ADD_UP.to_owned())
}

/// Refuses an amount no transaction can carry. Signing would reject it only
/// after the seed is derived (the value balance must fit `ZatBalance`), so it
/// is refused at review instead.
fn within_money_supply(value: u64) -> Result<u64, String> {
    if value <= MAX_MONEY {
        Ok(value)
    } else {
        Err("has a note value above the 21 million ZEC supply".to_owned())
    }
}

/// Verifies every output of `bundle` and returns its value balance (spends
/// minus outputs), checked against the declared `value_sum`.
fn verify_bundle(
    bundle: &orchard::pczt::Bundle,
    ironwood: bool,
    outputs: &mut Vec<VerifiedOutput>,
) -> Result<i128, OrchardError<String>> {
    let mut balance = 0i128;
    for (index, action) in bundle.actions().iter().enumerate() {
        let (spent, output) = verify_action(action, ironwood)
            .map_err(|e| OrchardError::Custom(format!("action {} {e}", index + 1)))?;
        // Each term is below 2^64, so this cannot overflow for any action count.
        balance += i128::from(spent) - i128::from(output.value);
        outputs.push(output);
    }
    let (magnitude, sign) = bundle.value_sum().magnitude_sign();
    let declared = match sign {
        orchard::value::Sign::Positive => i128::from(magnitude),
        orchard::value::Sign::Negative => -i128::from(magnitude),
    };
    if balance != declared || magnitude > MAX_MONEY {
        return Err(OrchardError::Custom(
            "bundle declares a value balance its notes do not add up to".to_owned(),
        ));
    }
    Ok(balance)
}

/// Verifies one action's output and returns the spent note's value with it.
fn verify_action(
    action: &orchard::pczt::Action,
    ironwood: bool,
) -> Result<(u64, VerifiedOutput), String> {
    let output = action.output();
    // Requires `recipient`, `value` and `rseed`, and recomputes `cmx` from them.
    output
        .verify_note_commitment(action.spend())
        .map_err(|e| describe_verify_error("note commitment", e))?;
    // Requires both note values and `rcv`, and recomputes `cv_net` from them.
    action
        .verify_cv_net()
        .map_err(|e| describe_verify_error("value commitment", e))?;
    let (Some(recipient), Some(value), Some(spent)) =
        (output.recipient(), output.value(), action.spend().value())
    else {
        return Err("lacks its recipient or a note value".to_owned());
    };
    Ok((
        within_money_supply(spent.inner())?,
        VerifiedOutput {
            ironwood,
            value: within_money_supply(value.inner())?,
            address: display_address(output.user_address().as_deref(), recipient)?,
        },
    ))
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
    let mut fee_total = 0u64;
    let mut outputs = Vec::new();
    let mut hidden_zero_value_outputs = 0u32;
    let mut returned = Vec::with_capacity(request.pczts().len());
    for (transaction, pczt) in (1u32..).zip(request.pczts()) {
        reject_unreviewable_pools(pczt)?;
        let plan = spend_plan(pczt)?;
        orchard_spends += plan.orchard;
        ironwood_spends += plan.ironwood;
        returned.push(plan.returned);
        let verified = verify_transaction(pczt)?;
        fee_total = fee_total
            .checked_add(verified.fee)
            .ok_or_else(|| AMOUNTS_DO_NOT_ADD_UP.to_owned())?;
        for VerifiedOutput {
            ironwood,
            value,
            address,
        } in verified.outputs
        {
            // A zero-value output moves no funds; it is counted, not listed.
            if value == 0 {
                hidden_zero_value_outputs += 1;
                continue;
            }
            outputs.push(ReviewedOutput {
                transaction,
                ironwood,
                value_zat: value,
                address,
            });
            visible_output_total = visible_output_total
                .checked_add(value)
                .ok_or_else(|| AMOUNTS_DO_NOT_ADD_UP.to_owned())?;
        }
    }
    let signature_count = orchard_spends + ironwood_spends;
    if signature_count == 0 || signature_count > MAX_BATCH_SIGNATURES {
        return Err("Vizor signing batch has an unsupported signature count.".to_owned());
    }
    check_response_size(&returned, envelope.get_request_id(), MAX_UR_PARTS)?;
    let warnings = vec![
        "Testnet only. Confirm the transaction details shown in Vizor before signing.".to_owned(),
    ];
    Ok(BatchReview {
        request_id_hex: hex::encode(envelope.get_request_id()),
        transaction_count: request.pczts().len() as u32,
        orchard_spend_count: orchard_spends as u32,
        ironwood_spend_count: ironwood_spends as u32,
        visible_output_total_zat: visible_output_total,
        fee_zat: fee_total,
        outputs,
        hidden_zero_value_outputs,
        request_digest: hex::encode(sha2::Sha256::digest(&cbor)),
        warnings,
    })
}

/// Signs a reviewed batch with the seed in a decrypted vault payload.
///
/// Called only from the JNI entry point. All work runs on the secret thread;
/// `payload` is dropped (and wiped) right after the seed is derived.
pub(crate) fn sign_batch_from_payload(
    cbor: Vec<u8>,
    digest: [u8; 32],
    payload: Zeroizing<Vec<u8>>,
    account_index: u32,
) -> Result<SignedBatch, ErrorCode> {
    secure_thread::run(move || {
        sign_batch_with(cbor, digest, account_index, move || {
            let seed = seed_from_vault_payload(&payload);
            drop(payload);
            seed
        })
    })
}

/// Signs `cbor` only if it passes every review policy check and is exactly
/// the request whose `digest` was reviewed. `derive` is called only after
/// both checks pass.
fn sign_batch_with(
    cbor: Vec<u8>,
    digest: [u8; 32],
    account_index: u32,
    derive: impl FnOnce() -> Result<SecretSeed, ErrorCode>,
) -> Result<SignedBatch, ErrorCode> {
    // Re-run every policy check on the exact bytes that will be signed.
    let review = inspect_vizor_batch(cbor.clone()).map_err(|_| ErrorCode::Policy)?;
    if review.request_digest != hex::encode(digest) {
        return Err(ErrorCode::Digest);
    }
    let (envelope, request) = decode_batch(cbor).map_err(|_| ErrorCode::Policy)?;
    let account = AccountId::try_from(account_index).map_err(|_| ErrorCode::Account)?;
    let mut expected_returned = 0usize;
    for pczt in request.pczts() {
        expected_returned += spend_plan(pczt)
            .map_err(|_| ErrorCode::Policy)?
            .returned
            .len();
    }

    let seed = derive()?;
    #[cfg(zigner_selftest)]
    crate::selftest::after_seed_derivation("sign");
    // The key types do not wipe themselves; their heap blocks are wiped by the
    // global allocator and their stack bytes vanish with the secret thread.
    let ask = {
        let usk = UnifiedSpendingKey::from_seed(&Network::TestNetwork, seed.as_bytes(), account)
            .map_err(|_| ErrorCode::Internal)?;
        drop(seed);
        orchard::keys::SpendAuthorizingKey::from(usk.orchard())
    };

    let mut all_signatures = Vec::with_capacity(request.pczts().len());
    for pczt in request.pczts().iter().cloned() {
        // The transported batch is intentionally compact and can omit spend FVKs.
        // Constructing the high-level signer still validates the PCZT structure and
        // gives us the canonical shielded sighash, but its Ironwood signing method
        // requires an FVK that the signature itself does not depend on. The crate's
        // low-level external-signer role is designed for this exact wire format.
        let sighash = Signer::new(pczt.clone())
            .map_err(|_| ErrorCode::Internal)?
            .shielded_sighash();
        let signed = pczt::roles::low_level_signer::Signer::new(pczt)
            .sign_orchard_with::<CompactSignError, _>(|_, bundle, _| {
                sign_bundle(bundle, sighash, &ask)
            })
            .and_then(|signer| {
                signer.sign_ironwood_with::<CompactSignError, _>(|_, bundle, _| {
                    sign_bundle(bundle, sighash, &ask)
                })
            })
            .map_err(|_| ErrorCode::Internal)?
            .finish();
        all_signatures.push(extract_orchard_spend_auth_signatures(&signed));
    }
    #[cfg(zigner_selftest)]
    crate::selftest::maybe_panic();

    // The response carries every signature present after signing, including
    // pre-existing ones; it must hold exactly the planned entries.
    let signature_count = all_signatures.iter().map(Vec::len).sum::<usize>();
    if signature_count != expected_returned {
        return Err(ErrorCode::Internal);
    }
    let result_cbor = batch_result_cbor(envelope.get_request_id(), all_signatures)?;
    Ok(SignedBatch {
        request_id_hex: hex::encode(envelope.get_request_id()),
        signature_count: u32::try_from(signature_count).map_err(|_| ErrorCode::Internal)?,
        ur_parts: encode_ur_parts(
            &result_cbor,
            &ZcashBatchSigResult::get_registry_type().get_type(),
        )?,
    })
}

fn sign_bundle(
    bundle: &mut orchard::pczt::Bundle,
    sighash: [u8; 32],
    ask: &orchard::keys::SpendAuthorizingKey,
) -> Result<(), CompactSignError> {
    for index in signable_action_indices(bundle) {
        bundle.actions_mut()[index]
            .sign(sighash, ask, UnwrapErr(SysRng))
            .map_err(|_| CompactSignError::Sign)?;
    }
    Ok(())
}

/// Exports the testnet account's viewing key for the seed in a decrypted
/// vault payload. Called only from the JNI entry point; all work runs on the
/// secret thread.
pub(crate) fn export_account_from_payload(
    payload: Zeroizing<Vec<u8>>,
    account_index: u32,
) -> Result<Vec<String>, ErrorCode> {
    secure_thread::run(move || {
        let seed = seed_from_vault_payload(&payload);
        drop(payload);
        export_account_with(seed?, account_index)
    })
}

fn export_account_with(seed: SecretSeed, account_index: u32) -> Result<Vec<String>, ErrorCode> {
    let account = AccountId::try_from(account_index).map_err(|_| ErrorCode::Account)?;
    #[cfg(zigner_selftest)]
    crate::selftest::after_seed_derivation("export");
    let ufvk = UnifiedSpendingKey::from_seed(&Network::TestNetwork, seed.as_bytes(), account)
        .map_err(|_| ErrorCode::Internal)?
        .to_unified_full_viewing_key()
        .encode(&Network::TestNetwork);
    let fingerprint = SeedFingerprint::from_seed(seed.as_bytes()).ok_or(ErrorCode::Internal)?;
    drop(seed);
    #[cfg(zigner_selftest)]
    crate::selftest::maybe_panic();
    let account =
        ZcashUnifiedFullViewingKey::new(ufvk, account_index, Some(ACCOUNT_NAME.to_owned()));
    let accounts = ZcashAccounts::new(fingerprint.to_bytes().to_vec(), vec![account]);
    let cbor: Vec<u8> = accounts.try_into().map_err(|_| ErrorCode::Internal)?;
    encode_ur_parts(&cbor, &ZcashAccounts::get_registry_type().get_type())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_fixtures::SEED;

    pub(crate) fn decode_parts(parts: &[String]) -> Vec<u8> {
        let mut decoder = ur::Decoder::default();
        for part in parts {
            decoder.receive(&part.to_lowercase()).unwrap();
        }
        decoder.message().unwrap().unwrap()
    }

    fn digest_of(cbor: &[u8]) -> [u8; 32] {
        sha2::Sha256::digest(cbor).into()
    }

    /// Signs `cbor` as the reviewed request with the fixture seed.
    pub(crate) fn sign_reviewed(cbor: Vec<u8>) -> Result<SignedBatch, ErrorCode> {
        let digest = digest_of(&cbor);
        sign_batch_with(cbor, digest, 0, || Ok(SecretSeed::from_bytes(&SEED)))
    }

    /// Like [`sign_reviewed`], but fails the test if the seed is derived.
    fn sign_without_deriving(cbor: Vec<u8>, digest: [u8; 32]) -> ErrorCode {
        sign_batch_with(cbor, digest, 0, || panic!("the seed must not be derived"))
            .err()
            .unwrap()
    }

    #[test]
    fn exported_account_is_a_valid_testnet_zcash_accounts_ur() {
        let parts = export_account_with(SecretSeed::from_bytes(&[7; 64]), 0).unwrap();
        let cbor = decode_parts(&parts);
        let accounts: ZcashAccounts = cbor.try_into().unwrap();
        assert_eq!(accounts.get_accounts().len(), 1);
        let account = &accounts.get_accounts()[0];
        assert_eq!(account.get_index(), 0);
        assert_eq!(account.get_name().as_deref(), Some("Zigner"));
        assert!(account.get_ufvk().starts_with("uviewtest"));
    }

    /// The UR parts were captured from the code before the JNI refactor, which
    /// took the seed from Kotlin's PBKDF2 and the name "Zigner" from Dart.
    #[test]
    fn export_from_payload_matches_the_golden_parts() {
        #[derive(serde::Deserialize)]
        struct Golden {
            payload_hex: String,
            ur_parts: Vec<String>,
        }
        let goldens: Vec<Golden> =
            serde_json::from_str(include_str!("../../../test_vectors/export_golden.json")).unwrap();
        assert_eq!(goldens.len(), 2);
        for golden in goldens {
            let payload = Zeroizing::new(hex::decode(golden.payload_hex).unwrap());
            assert_eq!(
                export_account_from_payload(payload, 0).unwrap(),
                golden.ur_parts
            );
        }
    }

    #[test]
    fn invalid_payloads_and_accounts_fail_with_their_codes() {
        assert_eq!(
            export_account_from_payload(Zeroizing::new(vec![17; 20]), 0).err(),
            Some(ErrorCode::Payload)
        );
        assert_eq!(
            export_account_with(SecretSeed::from_bytes(&SEED), 1 << 31).err(),
            Some(ErrorCode::Account)
        );
        let cbor = crate::test_fixtures::sign_batch_cbor(vec![crate::test_fixtures::build_pczt()]);
        let digest = digest_of(&cbor);
        assert_eq!(
            sign_batch_from_payload(cbor, digest, Zeroizing::new(vec![0; 3]), 0).err(),
            Some(ErrorCode::Payload)
        );
    }

    mod output_policy {
        use super::*;
        use crate::test_fixtures::{build_pczt_with, sign_batch_cbor, ExtraOutput};

        #[test]
        fn shielded_only_request_is_reviewed_and_signed() {
            let cbor = sign_batch_cbor(vec![build_pczt_with(ExtraOutput::None)]);
            let review = inspect_vizor_batch(cbor.clone()).unwrap();
            assert_eq!(review.transaction_count, 1);
            assert_eq!(review.orchard_spend_count, 0);
            assert_eq!(review.ironwood_spend_count, 1);

            // The response also carries the IO finalizer's padding-spend signature.
            let signed = sign_reviewed(cbor).unwrap();
            assert_eq!(signed.signature_count, review.ironwood_spend_count + 1);
        }

        #[test]
        fn transparent_output_is_rejected_before_review_and_signing() {
            let pczt = build_pczt_with(ExtraOutput::Transparent);
            assert_eq!(pczt.transparent().outputs().len(), 1);
            let cbor = sign_batch_cbor(vec![pczt]);

            let error = inspect_vizor_batch(cbor.clone()).unwrap_err();
            assert!(error.contains("transparent outputs"), "{error}");
            let digest = digest_of(&cbor);
            assert_eq!(sign_without_deriving(cbor, digest), ErrorCode::Policy);
        }

        #[test]
        fn sapling_output_is_rejected_before_review_and_signing() {
            let pczt = build_pczt_with(ExtraOutput::Sapling);
            assert!(!pczt.sapling().outputs().is_empty());
            let cbor = sign_batch_cbor(vec![pczt]);

            let error = inspect_vizor_batch(cbor.clone()).unwrap_err();
            assert!(error.contains("Sapling outputs"), "{error}");
            let digest = digest_of(&cbor);
            assert_eq!(sign_without_deriving(cbor, digest), ErrorCode::Policy);
        }

        #[test]
        fn one_unshown_output_rejects_the_whole_batch() {
            let cbor = sign_batch_cbor(vec![
                build_pczt_with(ExtraOutput::None),
                build_pczt_with(ExtraOutput::Transparent),
            ]);
            assert!(inspect_vizor_batch(cbor.clone()).is_err());
            let digest = digest_of(&cbor);
            assert_eq!(sign_without_deriving(cbor, digest), ErrorCode::Policy);
        }
    }

    mod reviewed_request_binding {
        use super::*;
        use crate::test_fixtures::{build_pczt, sign_batch_cbor, sign_batch_cbor_with_id};

        #[test]
        fn another_request_with_the_same_id_is_refused_without_deriving() {
            let a = sign_batch_cbor(vec![build_pczt()]);
            let b = sign_batch_cbor(vec![build_pczt()]);
            assert_ne!(a, b);
            let review_a = inspect_vizor_batch(a.clone()).unwrap();
            let review_b = inspect_vizor_batch(b.clone()).unwrap();
            assert_eq!(review_a.request_id_hex, review_b.request_id_hex);
            assert_eq!(sign_without_deriving(b, digest_of(&a)), ErrorCode::Digest);
            assert!(sign_reviewed(a).is_ok());
        }

        #[test]
        fn request_id_length_is_bounded_at_review() {
            let vizor_id = format!(
                "ironwood-migration-denominations-{:016x}-round-100-of-100",
                0x1234_5678_9abc_def0u64
            );
            for id in [vizor_id.into_bytes(), vec![b'x'; MAX_REQUEST_ID_BYTES]] {
                let cbor = sign_batch_cbor_with_id(vec![build_pczt()], id.clone());
                let review = inspect_vizor_batch(cbor.clone()).unwrap();
                assert_eq!(review.request_id_hex, hex::encode(&id));
                assert_eq!(
                    sign_reviewed(cbor).unwrap().request_id_hex,
                    hex::encode(&id)
                );
            }
            let long = sign_batch_cbor_with_id(vec![build_pczt()], vec![b'x'; 256]);
            assert_eq!(
                inspect_vizor_batch(long).unwrap_err(),
                "Vizor signing request id is too long."
            );
            let empty = sign_batch_cbor_with_id(vec![build_pczt()], Vec::new());
            assert!(inspect_vizor_batch(empty).is_err());
        }
    }

    mod signatures {
        use pczt::Pczt;

        use super::*;
        use crate::test_fixtures::{
            build_pczt, replace_preauthorized_signature, sign_batch_cbor, vizor_compact_view,
        };

        /// Every action that holds a signature in a request, with its bytes.
        fn supplied(pczt: &Pczt) -> Vec<((orchard::ValuePool, usize), [u8; 64])> {
            let mut out = Vec::new();
            for (pool, bundle) in [
                (orchard::ValuePool::Orchard, pczt.orchard()),
                (orchard::ValuePool::Ironwood, pczt.ironwood()),
            ] {
                for (index, action) in bundle.actions().iter().enumerate() {
                    if let Some(signature) = action.spend().spend_auth_sig() {
                        out.push(((pool, index), *signature));
                    }
                }
            }
            out
        }

        type SpendAuthKey = orchard::primitives::redpallas::VerificationKey<
            orchard::primitives::redpallas::SpendAuth,
        >;

        /// For every action of a request: its rk and whether it carries
        /// `alpha`; and the transaction sighash.
        #[allow(clippy::type_complexity)]
        fn verification_data(
            pczt: &Pczt,
        ) -> (
            Vec<((orchard::ValuePool, usize), SpendAuthKey, bool)>,
            [u8; 32],
        ) {
            let sighash = Signer::new(pczt.clone()).unwrap().shielded_sighash();
            let mut keys = Vec::new();
            let mut verifier = Verifier::new(pczt.clone());
            for pool in [orchard::ValuePool::Orchard, orchard::ValuePool::Ironwood] {
                let collect = |bundle: &orchard::pczt::Bundle| {
                    bundle
                        .actions()
                        .iter()
                        .enumerate()
                        .map(|(index, action)| {
                            let spend = action.spend();
                            ((pool, index), spend.rk().clone(), spend.alpha().is_some())
                        })
                        .collect::<Vec<_>>()
                };
                verifier = match pool {
                    orchard::ValuePool::Orchard if !pczt.orchard().actions().is_empty() => verifier
                        .with_orchard::<String, _>(|bundle| {
                            keys.extend(collect(bundle));
                            Ok(())
                        })
                        .unwrap(),
                    orchard::ValuePool::Ironwood if !pczt.ironwood().actions().is_empty() => {
                        verifier
                            .with_ironwood::<String, _>(|bundle| {
                                keys.extend(collect(bundle));
                                Ok(())
                            })
                            .unwrap()
                    }
                    _ => verifier,
                };
            }
            (keys, sighash)
        }

        /// Signs `pczts` and checks every returned signature: new ones must
        /// verify under the action's rk for the transaction sighash, supplied
        /// ones must be returned byte for byte, and the returned entries must
        /// be exactly the supplied plus the newly signed actions.
        fn check_signed_batch(pczts: Vec<Pczt>) {
            let cbor = sign_batch_cbor(pczts.clone());
            let review = inspect_vizor_batch(cbor.clone()).unwrap();
            let signed = sign_reviewed(cbor).unwrap();
            let result: ZcashBatchSigResult = decode_parts(&signed.ur_parts).try_into().unwrap();
            assert_eq!(hex::encode(result.get_request_id()), review.request_id_hex);
            let response = BatchSignResponse::parse(result.get_data()).unwrap();
            assert_eq!(response.signatures().len(), pczts.len());
            let mut new_signatures = 0;
            let mut total = 0;
            for (pczt, returned) in pczts.iter().zip(response.signatures()) {
                let supplied = supplied(pczt);
                let (keys, sighash) = verification_data(pczt);
                let signable = keys
                    .iter()
                    .filter(|(entry, _, has_alpha)| {
                        *has_alpha && !supplied.iter().any(|(s, _)| s == entry)
                    })
                    .map(|(entry, _, _)| *entry)
                    .collect::<Vec<_>>();
                let mut expected = supplied.iter().map(|(entry, _)| *entry).collect::<Vec<_>>();
                expected.extend(&signable);
                expected
                    .sort_by_key(|(pool, index)| (*pool == orchard::ValuePool::Ironwood, *index));
                let entries = returned
                    .iter()
                    .map(|s| (s.value_pool(), s.action_index()))
                    .collect::<Vec<_>>();
                assert_eq!(entries, expected);
                for signature in returned {
                    let entry = (signature.value_pool(), signature.action_index());
                    total += 1;
                    if let Some((_, bytes)) = supplied.iter().find(|(s, _)| *s == entry) {
                        assert_eq!(signature.signature(), bytes, "supplied signature changed");
                    } else {
                        let (_, rk, _) = keys.iter().find(|(k, _, _)| *k == entry).unwrap();
                        let sig =
                            orchard::primitives::redpallas::Signature::from(*signature.signature());
                        rk.verify(&sighash, &sig).expect("new signature verifies");
                        new_signatures += 1;
                    }
                }
            }
            assert_eq!(
                new_signatures,
                (review.orchard_spend_count + review.ironwood_spend_count) as usize
            );
            assert_eq!(total, signed.signature_count as usize);
        }

        #[test]
        fn new_signatures_verify_and_supplied_ones_pass_through() {
            check_signed_batch(vec![build_pczt()]);
            check_signed_batch(vec![vizor_compact_view(build_pczt())]);
            check_signed_batch(vec![
                build_pczt(),
                vizor_compact_view(build_pczt()),
                build_pczt(),
            ]);
        }

        /// Supplied signatures are not verified (unchanged behaviour): an
        /// invalid one is returned unchanged next to valid new signatures.
        #[test]
        fn invalid_supplied_signature_is_passed_through_unchanged() {
            let tampered = replace_preauthorized_signature(build_pczt(), [0x11; 64]);
            assert!(supplied(&tampered)
                .iter()
                .any(|(_, sig)| *sig == [0x11; 64]));
            check_signed_batch(vec![tampered, vizor_compact_view(build_pczt())]);
        }
    }

    mod response_size {
        use super::*;
        use crate::test_fixtures::{build_pczt, sign_batch_cbor, vizor_compact_view};

        #[test]
        fn prediction_matches_the_real_response() {
            for pczts in [
                vec![build_pczt()],
                vec![vizor_compact_view(build_pczt())],
                vec![build_pczt(), vizor_compact_view(build_pczt()), build_pczt()],
            ] {
                let cbor = sign_batch_cbor(pczts.clone());
                let (envelope, _) = decode_batch(cbor.clone()).unwrap();
                let returned = pczts
                    .iter()
                    .map(|pczt| spend_plan(pczt).unwrap().returned)
                    .collect::<Vec<_>>();
                let predicted = response_fragments(&returned, envelope.get_request_id()).unwrap();
                assert_eq!(predicted, sign_reviewed(cbor).unwrap().ur_parts.len());
            }
        }

        #[test]
        fn limit_accepts_the_boundary_and_rejects_one_entry_over() {
            let id = [0xab; 16];
            let mut entries = vec![(orchard::ValuePool::Ironwood, 0)];
            // Grow until one more entry needs one more QR part.
            loop {
                let mut next = entries.clone();
                next.push((orchard::ValuePool::Ironwood, entries.len()));
                let at = response_fragments(&[entries.clone()], &id).unwrap();
                let over = response_fragments(&[next.clone()], &id).unwrap();
                if over > at {
                    assert!(check_response_size(&[entries.clone()], &id, at).is_ok());
                    assert!(check_response_size(&[next], &id, at).is_err());
                    break;
                }
                entries = next;
            }
        }
    }

    #[test]
    fn secret_thread_stack_demand_has_headroom() {
        use crate::secure_thread::{tests::peak_stack_use, STACK_SIZE};
        use crate::test_fixtures::{build_pczt, sign_batch_cbor, vizor_compact_view};
        let payload = hex::decode(crate::test_fixtures::fixture_payload_hex()).unwrap();
        let export = peak_stack_use(move || {
            let seed = seed_from_vault_payload(&payload).unwrap();
            export_account_with(seed, 0).unwrap();
        });
        // The largest batch Zigner accepts: as many Vizor compact PCZTs as fit
        // under both MAX_BATCH_MESSAGES and the 80 KiB request limit.
        let compact = vizor_compact_view(build_pczt());
        let batch = |n: usize| sign_batch_cbor(vec![compact.clone(); n]);
        let mut count = 1;
        while count < MAX_BATCH_MESSAGES && decode_batch(batch(count + 1)).is_ok() {
            count += 1;
        }
        assert!(decode_batch(batch(count + 1)).is_err());
        let cbor = batch(count);
        println!(
            "largest accepted batch: {count} transactions, {} B",
            cbor.len()
        );
        let sign = peak_stack_use(move || {
            let signed = sign_reviewed(cbor).unwrap();
            assert_eq!(signed.signature_count as usize, count);
        });
        println!("secret thread stack peak: export {export} B, sign {sign} B");
        assert!(
            export * 2 <= STACK_SIZE && sign * 2 <= STACK_SIZE,
            "{export} {sign}"
        );
    }

    /// The batch the device integration test signs after importing the public
    /// test mnemonic. Regenerate with `ZIGNER_WRITE_DEVICE_FIXTURE=1 cargo test`.
    #[test]
    fn committed_device_fixture_is_reviewable_and_signable() {
        use crate::test_fixtures::{build_pczt, sign_batch_cbor_with_id, vizor_compact_view};
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../test_vectors/sign_batch_fixture.hex"
        );
        if std::env::var_os("ZIGNER_WRITE_DEVICE_FIXTURE").is_some() {
            let cbor = sign_batch_cbor_with_id(
                vec![vizor_compact_view(build_pczt())],
                b"zigner-device-fixture".to_vec(),
            );
            std::fs::write(path, hex::encode(cbor) + "\n").unwrap();
        }
        let cbor = hex::decode(std::fs::read_to_string(path).unwrap().trim()).unwrap();
        let review = inspect_vizor_batch(cbor.clone()).unwrap();
        assert_eq!(review.request_id_hex, hex::encode(b"zigner-device-fixture"));
        let digest = digest_of(&cbor);
        let payload =
            Zeroizing::new(hex::decode(crate::test_fixtures::fixture_payload_hex()).unwrap());
        let signed = sign_batch_from_payload(cbor, digest, payload, 0).unwrap();
        assert_eq!(signed.signature_count, 1);
    }

    /// The device integration test embeds the golden parts and the batch.
    #[test]
    fn integration_test_fixtures_match_the_shared_vectors() {
        #[derive(serde::Deserialize)]
        struct Golden {
            ur_parts: Vec<String>,
        }
        let dart = include_str!("../../../integration_test/vault_fixtures.dart");
        let compact = dart.replace(['\'', '\n', ' ', ','], "");
        let goldens: Vec<Golden> =
            serde_json::from_str(include_str!("../../../test_vectors/export_golden.json")).unwrap();
        for part in &goldens[0].ur_parts {
            assert!(dart.contains(&format!("'{part}'")), "{part}");
        }
        let batch = include_str!("../../../test_vectors/sign_batch_fixture.hex").trim();
        assert!(compact.contains(&format!("signBatchFixtureHex={batch};")));
        assert!(dart.contains(&hex::encode(b"zigner-device-fixture")));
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
            FEE, PAYMENT_VALUE,
        };

        /// Asserts that both review and signing refuse the request (signing
        /// without deriving the seed), and returns the review error.
        fn assert_refused(pczt: Pczt) -> String {
            let cbor = sign_batch_cbor(vec![pczt]);
            let review_error = inspect_vizor_batch(cbor.clone()).unwrap_err();
            let digest = digest_of(&cbor);
            assert_eq!(sign_without_deriving(cbor, digest), ErrorCode::Policy);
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
            let output = |value_zat, address| ReviewedOutput {
                transaction: 1,
                ironwood: true,
                value_zat,
                address,
            };
            let mut outputs = review.outputs.clone();
            outputs.sort_by_key(|output| output.value_zat);
            assert_eq!(
                outputs,
                vec![
                    output(PAYMENT_VALUE, payee_user_address()),
                    output(CHANGE_VALUE, change_address()),
                ]
            );
            assert_eq!(review.hidden_zero_value_outputs, 0);
            assert_eq!(
                review.visible_output_total_zat,
                PAYMENT_VALUE + CHANGE_VALUE
            );
            assert_eq!(review.fee_zat, FEE);
        }

        #[test]
        fn honest_request_is_reviewed_and_signed() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            assert_honest_review(&inspect_vizor_batch(cbor.clone()).unwrap());
            assert!(sign_reviewed(cbor).is_ok());
        }

        #[test]
        fn honest_compact_vizor_request_is_reviewed_and_signed() {
            let pczt = vizor_compact_view(build_pczt());
            let cbor = sign_batch_cbor(vec![pczt]);
            assert_honest_review(&inspect_vizor_batch(cbor.clone()).unwrap());
            assert!(sign_reviewed(cbor).is_ok());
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

            let signed = sign_reviewed(cbor).unwrap();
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

    mod fee {
        use super::*;
        use crate::test_fixtures::{
            build_pczt, build_pczt_with, sign_batch_cbor, spoof_ironwood_value_sum,
            vizor_compact_view, ExtraOutput, FEE,
        };

        #[test]
        fn fee_matches_the_fixture_in_full_and_compact_views() {
            for pczt in [build_pczt(), vizor_compact_view(build_pczt())] {
                let review = inspect_vizor_batch(sign_batch_cbor(vec![pczt])).unwrap();
                assert_eq!(review.fee_zat, FEE);
            }
        }

        #[test]
        fn batch_fee_and_outputs_sum_across_transactions() {
            let cbor = sign_batch_cbor(vec![
                build_pczt(),
                vizor_compact_view(build_pczt()),
                build_pczt(),
            ]);
            let review = inspect_vizor_batch(cbor).unwrap();
            assert_eq!(review.fee_zat, 3 * FEE);
            let transactions = review
                .outputs
                .iter()
                .map(|output| output.transaction)
                .collect::<Vec<_>>();
            assert_eq!(transactions, [1, 1, 2, 2, 3, 3]);
            assert_eq!(
                review.visible_output_total_zat,
                review.outputs.iter().map(|o| o.value_zat).sum::<u64>()
            );
        }

        #[test]
        fn zero_value_outputs_are_hidden_but_counted() {
            let pczt = build_pczt_with(ExtraOutput::ZeroValue);
            let cbor = sign_batch_cbor(vec![vizor_compact_view(pczt)]);
            let review = inspect_vizor_batch(cbor.clone()).unwrap();
            assert_eq!(review.hidden_zero_value_outputs, 1);
            assert_eq!(review.outputs.len(), 2);
            assert!(review.outputs.iter().all(|output| output.value_zat > 0));
            assert_eq!(review.fee_zat, FEE);
            assert!(sign_reviewed(cbor).is_ok());
        }

        #[test]
        fn declared_value_balance_must_match_the_notes() {
            for (magnitude, negative) in [(FEE + 2_000, false), (FEE, true)] {
                let cbor = sign_batch_cbor(vec![spoof_ironwood_value_sum(magnitude, negative)]);
                let error = inspect_vizor_batch(cbor.clone()).unwrap_err();
                assert!(
                    error.contains("value balance its notes do not add up to"),
                    "{error}"
                );
                let digest = digest_of(&cbor);
                assert_eq!(sign_without_deriving(cbor, digest), ErrorCode::Policy);
            }
        }

        #[test]
        fn negative_or_oversized_fee_is_refused() {
            assert_eq!(fee_from_balances(FEE.into(), 0), Ok(FEE));
            assert_eq!(fee_from_balances(-5, 5), Ok(0));
            assert_eq!(
                fee_from_balances(10, -20),
                Err(AMOUNTS_DO_NOT_ADD_UP.to_owned())
            );
            assert!(fee_from_balances(u64::MAX.into(), 1).is_err());
            assert_eq!(fee_from_balances(MAX_MONEY.into(), 0), Ok(MAX_MONEY));
            assert!(fee_from_balances(i128::from(MAX_MONEY) + 1, 0).is_err());
        }

        #[test]
        fn note_values_above_the_money_supply_are_refused() {
            assert_eq!(within_money_supply(MAX_MONEY), Ok(MAX_MONEY));
            assert!(within_money_supply(MAX_MONEY + 1).is_err());
            assert!(within_money_supply(u64::MAX).is_err());
        }

        #[test]
        fn empty_bundle_must_not_declare_a_balance() {
            assert!(require_empty_balance(&(0, false), "Orchard").is_ok());
            assert!(require_empty_balance(&(0, true), "Orchard").is_ok());
            assert!(require_empty_balance(&(1, false), "Orchard").is_err());
        }
    }
}
