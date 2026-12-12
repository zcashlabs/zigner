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
use zcash_protocol::{consensus::Network, constants::testnet, value::MAX_MONEY};
use zeroize::Zeroizing;
use zip32::{fingerprint::SeedFingerprint, AccountId};

use crate::bip39_seed::{seed_from_vault_payload, SecretSeed};
use crate::error_code::ErrorCode;
use crate::view_keys::{self, Class, EncodedViewKeys, ViewKeys};
use crate::{secure_thread, ur_scan};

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
const MAX_BATCH_ACTIONS: usize = 1024;
const PCZT_BATCH_HEADER_BYTES: usize = 12;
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
const MAX_RESPONSE_UR_CHARS: usize = 320;
const MAX_USER_ADDRESS_BYTES: usize = 1024;

#[derive(Debug, Clone)]
pub struct UrScanProgress {
    pub complete: bool,
    pub progress: u32,
    pub cbor: Option<Vec<u8>>,
}

/// Who an output pays, judged only with keys derived from Zigner's own seed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputKind {
    /// Not an address of this signer's account: the money leaves it.
    SentToOthers,
    /// One of this account's own (external) addresses.
    OwnAddress,
    /// This account's change address.
    Change,
    /// Change detection is off: no label could be backed by a key.
    Unlabelled,
}

/// What an output's memo holds (ZIP 302).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemoKind {
    /// No memo.
    None,
    /// UTF-8 text.
    Text,
    /// Bytes that are not text: arbitrary data or a format not yet defined.
    Binary,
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
    pub kind: OutputKind,
    pub memo_kind: MemoKind,
    /// The memo, decrypted from the note ciphertext the transaction carries:
    /// the text, or for a binary memo its bytes in hex without the trailing
    /// zero padding. Empty when there is no memo.
    pub memo: String,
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
    /// Whether every output was labelled with this signer's viewing keys.
    /// When false, every kind is `Unlabelled` and the three totals below are 0.
    pub labelled: bool,
    /// What leaves the account (labelled reviews only).
    pub sent_total_zat: u64,
    /// What goes to the account's own external addresses (labelled only).
    pub own_address_total_zat: u64,
    /// What returns as change (labelled only).
    pub change_total_zat: u64,
    /// SHA-256 of the request bytes.
    pub request_digest: String,
    /// Commits to the request and to every label shown (see [`review_digest`]).
    /// Signing refuses unless the seed's own keys give this same digest.
    pub review_digest: String,
    pub warnings: Vec<String>,
    /// The fee is more than twice the ZIP-317 conventional fee for these
    /// transactions. A warning says so too.
    pub high_fee: bool,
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
            let part = encoder.next_part().map_err(|_| ErrorCode::Internal)?;
            if part.len() > MAX_RESPONSE_UR_CHARS {
                return Err(ErrorCode::Internal);
            }
            Ok(part.to_ascii_uppercase())
        })
        .collect()
}

#[flutter_rust_bridge::frb(sync)]
pub fn reset_vizor_scan() {
    ur_scan::reset();
}

#[flutter_rust_bridge::frb(sync)]
pub fn receive_vizor_ur_part(part: String) -> Result<UrScanProgress, String> {
    ur_scan::receive(&part)
}

fn decode_batch(cbor: &[u8]) -> Result<(ZcashSignBatch, BatchSignRequest), String> {
    if cbor.is_empty() || cbor.len() > MAX_BATCH_CBOR_BYTES {
        return Err("Vizor signing request exceeds the 80 KiB safety limit.".to_owned());
    }
    let mut decoder = minicbor::Decoder::new(cbor);
    let envelope = decoder
        .decode::<ZcashSignBatch>()
        .map_err(|_| "Invalid zcash-sign-batch envelope.")?;
    if decoder.position() != cbor.len() {
        return Err("Unexpected data after the zcash-sign-batch envelope.".to_owned());
    }
    if envelope.get_request_id().is_empty() {
        return Err("Vizor signing request has no request id.".to_owned());
    }
    if envelope.get_request_id().len() > MAX_REQUEST_ID_BYTES {
        return Err("Vizor signing request id is too long.".to_owned());
    }

    let data = envelope.get_data();
    // The versioned PCZB header precedes Postcard's transaction-vector length.
    // The library parser still validates the header and every transaction.
    let body = data
        .get(PCZT_BATCH_HEADER_BYTES..)
        .ok_or("Invalid PCZT signing batch.")?;
    let (count, _) =
        postcard::take_from_bytes::<usize>(body).map_err(|_| "Invalid PCZT signing batch.")?;
    if !(1..=MAX_BATCH_MESSAGES).contains(&count) {
        return Err("Vizor signing batch has an unsupported transaction count.".to_owned());
    }
    let request = BatchSignRequest::parse(data).map_err(|_| "Invalid PCZT signing batch.")?;
    if request.pczts().len() != count {
        return Err("Vizor signing batch has an inconsistent transaction count.".to_owned());
    }
    Ok((envelope, request))
}

fn validate_batch_structure(request: &BatchSignRequest) -> Result<(), String> {
    let mut actions = 0;
    for pczt in request.pczts() {
        reject_unreviewable_pools(pczt)?;
        // PCZT exposes the SLIP-44 field through its Serde representation.
        let global = serde_json::to_value(pczt.global())
            .map_err(|_| "The signing request has invalid network data.")?;
        if global["coin_type"].as_u64() != Some(u64::from(testnet::COIN_TYPE)) {
            return Err("This prototype signs testnet requests only.".to_owned());
        }
        actions += pczt.orchard().actions().len() + pczt.ironwood().actions().len();
        if actions > MAX_BATCH_ACTIONS {
            return Err("Vizor signing batch has too many shielded actions.".to_owned());
        }
    }
    Ok(())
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
        let mut signable = 0;
        for (index, action) in bundle.actions().iter().enumerate() {
            let spend = action.spend();
            if spend.spend_auth_sig().is_some() {
                returned.push((pool, index));
            } else if spend.alpha().is_some() {
                signable += 1;
                returned.push((pool, index));
            }
        }
        signable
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
    recipient: orchard::Address,
    memo: DisplayedMemo,
}

/// A memo as the review shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
struct DisplayedMemo {
    kind: MemoKind,
    text: String,
}

impl DisplayedMemo {
    const NONE: Self = Self {
        kind: MemoKind::None,
        text: String::new(),
    };

    /// Reads a 512-byte memo field per ZIP 302.
    fn parse(bytes: &[u8; 512]) -> Self {
        use zcash_protocol::memo::{Memo, MemoBytes};
        let parsed = MemoBytes::from_bytes(bytes)
            .ok()
            .and_then(|memo| Memo::try_from(&memo).ok());
        match parsed {
            Some(Memo::Empty) => Self::NONE,
            Some(Memo::Text(text)) => Self {
                kind: MemoKind::Text,
                text: text.trim_end_matches('\0').to_owned(),
            },
            // Arbitrary data, a future format, or text that is not valid UTF-8.
            _ => {
                let used = bytes.iter().rposition(|&b| b != 0).map_or(0, |i| i + 1);
                Self {
                    kind: MemoKind::Binary,
                    text: hex::encode(&bytes[..used]),
                }
            }
        }
    }
}

/// Decrypts the output's note ciphertext with the sender's ephemeral key,
/// which `rseed` and the spent nullifier determine, and returns its memo.
///
/// The ciphertext is what the recipient receives, and the sighash commits to
/// it. Decryption succeeds only if it holds exactly the committed note (the
/// library checks the decrypted note against `cmx` and the ephemeral key), so
/// the memo returned is the one being signed.
fn recover_memo(action: &orchard::pczt::Action) -> Result<[u8; 512], String> {
    use orchard::note::{Nullifier, RandomSeed, Rho};
    use orchard::note_encryption::{IronwoodDomain, OrchardDomain};
    use orchard::NoteVersion;
    use zcash_note_encryption::{try_output_recovery_with_pkd_esk, Domain};

    let output = action.output();
    let (Some(recipient), Some(value), Some(rseed)) =
        (output.recipient(), output.value(), output.rseed())
    else {
        return Err("lacks the data needed to read its memo".to_owned());
    };
    let nullifier: &Nullifier = action.spend().nullifier();
    let rho = Option::<Rho>::from(Rho::from_bytes(&nullifier.to_bytes()))
        .ok_or_else(|| "has an invalid nullifier".to_owned())?;
    let rseed: RandomSeed = *rseed;
    let note = Option::from(orchard::Note::from_parts(
        *recipient,
        *value,
        rho,
        rseed,
        *output.note_version(),
    ))
    .ok_or_else(|| "has an invalid output note".to_owned())?;
    let recovered = match output.note_version() {
        NoteVersion::V2 => {
            let esk = OrchardDomain::derive_esk(&note).expect("Orchard notes derive esk");
            try_output_recovery_with_pkd_esk(
                &OrchardDomain::for_pczt_action(action),
                OrchardDomain::get_pk_d(&note),
                esk,
                action,
            )
        }
        NoteVersion::V3 => {
            let esk = IronwoodDomain::derive_esk(&note).expect("Ironwood notes derive esk");
            try_output_recovery_with_pkd_esk(
                &IronwoodDomain::for_pczt_action(action),
                IronwoodDomain::get_pk_d(&note),
                esk,
                action,
            )
        }
    };
    recovered
        .map(|(_, _, memo)| memo)
        .ok_or_else(|| "has a note ciphertext that does not hold its committed note".to_owned())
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
    if let Some(value) = output.value() {
        within_money_supply(value.inner())?;
    }
    if let Some(value) = action.spend().value() {
        within_money_supply(value.inner())?;
    }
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
    // A zero-value output moves no funds and is not listed; the builder may
    // randomize its ciphertext, so it carries no memo to read.
    let memo = if value.inner() == 0 {
        DisplayedMemo::NONE
    } else {
        DisplayedMemo::parse(&recover_memo(action)?)
    };
    Ok((
        spent.inner(),
        VerifiedOutput {
            ironwood,
            value: value.inner(),
            address: display_address(output.user_address().as_deref(), recipient)?,
            recipient: *recipient,
            memo,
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
        Some(user_address) if user_address.len() > MAX_USER_ADDRESS_BYTES => {
            Err("has a user address that exceeds the size limit".to_owned())
        }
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

/// Every action's recipient in one transaction, by pool, in action order.
#[derive(Clone)]
struct TransactionRecipients {
    orchard: Vec<orchard::Address>,
    ironwood: Vec<orchard::Address>,
}

/// A batch that passed every policy check, before labelling.
struct Reviewed {
    /// The unlabelled review.
    review: BatchReview,
    request_digest: [u8; 32],
    recipients: Vec<TransactionRecipients>,
    /// The pool and action index of each visible output, in review order.
    listed: Vec<(usize, usize)>,
    request: BatchSignRequest,
    request_id: Vec<u8>,
    expected_returned: usize,
}

const REVIEW_DIGEST_TAG: &[u8] = b"org.zcash.zigner/review/v1";

/// The digest that binds a review to its request and to the labels shown.
///
/// ```text
/// SHA-256( "org.zcash.zigner/review/v1"
///       || request digest (32 bytes)
///       || mode: 00 unlabelled, 01 labelled
///       || labelled only: tx count (u32 LE), then for each transaction
///            Orchard action count (u32 LE), one class byte per action,
///            Ironwood action count (u32 LE), one class byte per action )
/// ```
///
/// Every action is covered, zero-value ones included. Totals are functions of
/// the request and the classes, so they need no separate commitment. The mode
/// is hashed, so a labelled review can never pass as unlabelled or the reverse.
fn review_digest(request_digest: &[u8; 32], classes: Option<&[[Vec<Class>; 2]]>) -> [u8; 32] {
    let mut hash = sha2::Sha256::new();
    hash.update(REVIEW_DIGEST_TAG);
    hash.update(request_digest);
    match classes {
        None => hash.update([0u8]),
        Some(transactions) => {
            hash.update([1u8]);
            hash.update((transactions.len() as u32).to_le_bytes());
            for pools in transactions {
                for pool in pools {
                    hash.update((pool.len() as u32).to_le_bytes());
                    hash.update(pool.iter().map(|class| *class as u8).collect::<Vec<_>>());
                }
            }
        }
    }
    hash.finalize().into()
}

/// The class of every action of `recipients`, by transaction and pool.
fn classes(recipients: &[TransactionRecipients], keys: &ViewKeys) -> Vec<[Vec<Class>; 2]> {
    recipients
        .iter()
        .map(|transaction| {
            [&transaction.orchard, &transaction.ironwood]
                .map(|pool| pool.iter().map(|address| keys.classify(address)).collect())
        })
        .collect()
}

#[derive(Default)]
struct ReviewOutputs {
    visible: Vec<ReviewedOutput>,
    listed: Vec<(usize, usize)>,
    hidden: u32,
    total_zat: u64,
}

impl ReviewOutputs {
    fn add_transaction(
        &mut self,
        transaction: u32,
        outputs: Vec<VerifiedOutput>,
    ) -> Result<TransactionRecipients, String> {
        let mut pools = TransactionRecipients {
            orchard: Vec::new(),
            ironwood: Vec::new(),
        };
        for output in outputs {
            let pool = if output.ironwood {
                &mut pools.ironwood
            } else {
                &mut pools.orchard
            };
            let action_index = pool.len();
            pool.push(output.recipient);
            if output.value == 0 {
                self.hidden += 1;
                continue;
            }
            self.total_zat = add_zat(self.total_zat, output.value)?;
            self.listed
                .push((usize::from(output.ironwood), action_index));
            self.visible.push(ReviewedOutput {
                transaction,
                ironwood: output.ironwood,
                value_zat: output.value,
                address: output.address,
                kind: OutputKind::Unlabelled,
                memo_kind: output.memo.kind,
                memo: output.memo.text,
            });
        }
        Ok(pools)
    }
}

fn add_zat(total_zat: u64, value_zat: u64) -> Result<u64, String> {
    total_zat
        .checked_add(value_zat)
        .ok_or_else(|| AMOUNTS_DO_NOT_ADD_UP.to_owned())
}

fn batch_spend_plan(request: &BatchSignRequest) -> Result<(u32, u32, Vec<SpendPlan>), String> {
    let mut plans = Vec::with_capacity(request.pczts().len());
    let (mut orchard_spends, mut ironwood_spends) = (0, 0);
    for pczt in request.pczts() {
        let plan = spend_plan(pczt)?;
        orchard_spends += plan.orchard;
        ironwood_spends += plan.ironwood;
        plans.push(plan);
    }
    if !(1..=MAX_BATCH_SIGNATURES).contains(&(orchard_spends + ironwood_spends)) {
        return Err("Vizor signing batch has an unsupported signature count.".to_owned());
    }
    Ok((orchard_spends as u32, ironwood_spends as u32, plans))
}

/// Runs every policy check on `cbor` and verifies every output.
fn review_unlabelled(cbor: &[u8]) -> Result<Reviewed, String> {
    let (envelope, request) = decode_batch(cbor)?;
    validate_batch_structure(&request)?;
    let (orchard_spend_count, ironwood_spend_count, plans) = batch_spend_plan(&request)?;
    let returned: Vec<_> = plans.into_iter().map(|plan| plan.returned).collect();
    let request_id = envelope.get_request_id().to_vec();
    check_response_size(&returned, &request_id, MAX_UR_PARTS)?;

    let mut fee_total_zat = 0;
    let mut conventional_fee_zat = 0;
    let mut outputs = ReviewOutputs::default();
    let mut recipients = Vec::with_capacity(request.pczts().len());
    for (transaction, pczt) in (1u32..).zip(request.pczts()) {
        let verified = verify_transaction(pczt)?;
        fee_total_zat = add_zat(fee_total_zat, verified.fee)?;
        conventional_fee_zat += zip317_conventional_fee(verified.outputs.len());
        recipients.push(outputs.add_transaction(transaction, verified.outputs)?);
    }
    let high_fee = fee_is_high(fee_total_zat, conventional_fee_zat);
    let mut warnings = vec![
        "Testnet only. Confirm the transaction details shown in Vizor before signing.".to_owned(),
    ];
    if high_fee {
        warnings.push(HIGH_FEE.to_owned());
    }
    let request_digest: [u8; 32] = sha2::Sha256::digest(cbor).into();
    Ok(Reviewed {
        review: BatchReview {
            request_id_hex: hex::encode(&request_id),
            transaction_count: request.pczts().len() as u32,
            orchard_spend_count,
            ironwood_spend_count,
            visible_output_total_zat: outputs.total_zat,
            fee_zat: fee_total_zat,
            outputs: outputs.visible,
            hidden_zero_value_outputs: outputs.hidden,
            labelled: false,
            sent_total_zat: 0,
            own_address_total_zat: 0,
            change_total_zat: 0,
            request_digest: hex::encode(request_digest),
            review_digest: hex::encode(review_digest(&request_digest, None)),
            warnings,
            high_fee,
        },
        request_digest,
        recipients,
        listed: outputs.listed,
        request,
        request_id,
        expected_returned: returned.iter().map(Vec::len).sum(),
    })
}

const HIGH_FEE: &str =
    "Unusually high fee: it is more than twice the standard fee for these transactions. Check it before signing.";

/// ZIP-317's conventional fee for one transaction with `actions` shielded
/// actions (each Orchard or Ironwood action holds one output).
fn zip317_conventional_fee(actions: usize) -> u64 {
    const MARGINAL_FEE: u64 = 5_000;
    const GRACE_ACTIONS: u64 = 2;
    MARGINAL_FEE.saturating_mul(GRACE_ACTIONS.max(actions as u64))
}

fn fee_is_high(fee: u64, conventional: u64) -> bool {
    fee > conventional.saturating_mul(2)
}

const UNUSUAL_ORCHARD_PAYMENT: &str =
    "Unusual: an Orchard-pool output pays an address outside this account. Check it carefully.";

/// Labels every output of `reviewed` with `keys`.
fn label(reviewed: Reviewed, keys: &ViewKeys) -> BatchReview {
    let Reviewed {
        mut review,
        request_digest,
        recipients,
        listed,
        ..
    } = reviewed;
    let all = classes(&recipients, keys);
    let (mut sent, mut own, mut change) = (0u64, 0u64, 0u64);
    let mut unusual = false;
    assert_eq!(review.outputs.len(), listed.len());
    for (output, (pool, action)) in review.outputs.iter_mut().zip(listed) {
        // Each total is a part of the checked visible total, so none overflows.
        output.kind = match all[output.transaction as usize - 1][pool][action] {
            Class::NotThisAccount => {
                sent += output.value_zat;
                unusual |= !output.ironwood;
                OutputKind::SentToOthers
            }
            Class::OwnExternal => {
                own += output.value_zat;
                OutputKind::OwnAddress
            }
            Class::Change => {
                change += output.value_zat;
                OutputKind::Change
            }
        };
    }
    if unusual {
        review.warnings.push(UNUSUAL_ORCHARD_PAYMENT.to_owned());
    }
    review.labelled = true;
    review.sent_total_zat = sent;
    review.own_address_total_zat = own;
    review.change_total_zat = change;
    review.review_digest = hex::encode(review_digest(&request_digest, Some(&all)));
    review
}

/// Reviews `cbor`, labelling it with `session` keys when present. Labelling
/// runs on the secret thread; if it fails the review stays unlabelled, which
/// never shows a label it cannot back.
fn review_with(cbor: &[u8], session: Option<EncodedViewKeys>) -> Result<BatchReview, String> {
    let reviewed = review_unlabelled(cbor)?;
    let Some(blob) = session else {
        return Ok(reviewed.review);
    };
    let unlabelled = reviewed.review.clone();
    Ok(secure_thread::run(move || {
        let keys = ViewKeys::parse(&blob[..])?;
        drop(blob);
        Ok(label(reviewed, &keys))
    })
    .unwrap_or(unlabelled))
}

#[flutter_rust_bridge::frb(sync)]
pub fn inspect_vizor_batch(cbor: Vec<u8>) -> Result<BatchReview, String> {
    review_with(&cbor, view_keys::session())
}

/// Wipes the viewing keys of the unlocked session. Dart calls this first
/// whenever it locks; Android also calls it when Zigner stops.
#[flutter_rust_bridge::frb(sync)]
pub fn clear_review_session() {
    view_keys::clear()
}

/// Signs a reviewed batch with the seed in a decrypted vault payload.
///
/// Called only from the JNI entry point. All work runs on the secret thread;
/// `payload` is dropped (and wiped) right after the seed is derived.
pub(crate) fn sign_batch_from_payload(
    cbor: Vec<u8>,
    digest: [u8; 32],
    review_digest: [u8; 32],
    payload: Zeroizing<Vec<u8>>,
    account_index: u32,
) -> Result<SignedBatch, ErrorCode> {
    let session = view_keys::session();
    secure_thread::run(move || {
        let request = ReviewedRequest {
            cbor,
            digest,
            review_digest,
        };
        sign_batch_with(request, session, account_index, move || {
            let seed = seed_from_vault_payload(&payload);
            drop(payload);
            seed
        })
    })
}

/// What the user reviewed: the request bytes, their digest, and the review
/// digest that commits to the labels shown.
pub(crate) struct ReviewedRequest {
    pub(crate) cbor: Vec<u8>,
    pub(crate) digest: [u8; 32],
    pub(crate) review_digest: [u8; 32],
}

/// Signs a request only if it passes every review policy check, is exactly
/// the request that was reviewed, and showed exactly the labels this signer's
/// own keys give.
///
/// `derive` is called only after every check that needs no seed has passed.
/// A labelled review is then checked against labels recomputed from the
/// seed, before anything is signed: a wrong or tampered viewing key (in
/// `session` or in storage) can only cause a refusal.
fn sign_batch_with(
    reviewed: ReviewedRequest,
    session: Option<EncodedViewKeys>,
    account_index: u32,
    derive: impl FnOnce() -> Result<SecretSeed, ErrorCode>,
) -> Result<SignedBatch, ErrorCode> {
    let ReviewedRequest {
        cbor,
        digest,
        review_digest: shown,
    } = reviewed;
    // Re-run every policy check on the exact bytes that will be signed.
    if cbor.len() > MAX_BATCH_CBOR_BYTES {
        return Err(ErrorCode::Policy);
    }
    if <[u8; 32]>::from(sha2::Sha256::digest(&cbor)) != digest {
        return Err(ErrorCode::Digest);
    }
    let review = review_unlabelled(&cbor).map_err(|_| ErrorCode::Policy)?;
    // An unlabelled review showed every output with no label: nothing to confirm.
    let labelled = shown != review_digest(&digest, None);
    if labelled {
        // Reject a digest the session's keys cannot give, without the seed.
        if let Some(blob) = session {
            let keys = ViewKeys::parse(&blob[..]).map_err(|_| ErrorCode::Review)?;
            drop(blob);
            if shown != review_digest(&digest, Some(&classes(&review.recipients, &keys))) {
                return Err(ErrorCode::Review);
            }
        }
    }
    let Reviewed {
        request,
        request_id,
        expected_returned,
        recipients,
        ..
    } = review;
    let account = AccountId::try_from(account_index).map_err(|_| ErrorCode::Account)?;
    let sighashes = signing_sighashes(&request)?;

    let seed = derive()?;
    #[cfg(zigner_selftest)]
    crate::selftest::after_seed_derivation("sign");
    // The key types do not wipe themselves; their heap blocks are wiped by the
    // global allocator and their stack bytes vanish with the secret thread.
    let ask = {
        let usk = UnifiedSpendingKey::from_seed(&Network::TestNetwork, seed.as_bytes(), account)
            .map_err(|_| ErrorCode::Internal)?;
        drop(seed);
        if labelled {
            let keys = ViewKeys::from_fvk(&orchard::keys::FullViewingKey::from(usk.orchard()));
            if shown != review_digest(&digest, Some(&classes(&recipients, &keys))) {
                return Err(ErrorCode::Review);
            }
        }
        orchard::keys::SpendAuthorizingKey::from(usk.orchard())
    };

    let all_signatures = sign_transactions(&request, sighashes, &ask)?;
    #[cfg(zigner_selftest)]
    crate::selftest::maybe_panic();

    // The response carries every signature present after signing, including
    // pre-existing ones; it must hold exactly the planned entries.
    let signature_count = all_signatures.iter().map(Vec::len).sum::<usize>();
    if signature_count != expected_returned {
        return Err(ErrorCode::Internal);
    }
    let result_cbor = batch_result_cbor(&request_id, all_signatures)?;
    Ok(SignedBatch {
        request_id_hex: hex::encode(request_id),
        signature_count: u32::try_from(signature_count).map_err(|_| ErrorCode::Internal)?,
        ur_parts: encode_ur_parts(
            &result_cbor,
            &ZcashBatchSigResult::get_registry_type().get_type(),
        )?,
    })
}

// The high-level Signer validates the structure and supplies the canonical sighash.
// The low-level role can sign compact PCZTs whose spend FVKs were redacted.
fn signing_sighashes(request: &BatchSignRequest) -> Result<Vec<[u8; 32]>, ErrorCode> {
    request
        .pczts()
        .iter()
        .map(|pczt| {
            Signer::new(pczt.clone())
                .map(|signer| signer.shielded_sighash())
                .map_err(|_| ErrorCode::Policy)
        })
        .collect()
}

fn sign_transactions(
    request: &BatchSignRequest,
    sighashes: Vec<[u8; 32]>,
    ask: &orchard::keys::SpendAuthorizingKey,
) -> Result<Vec<Vec<pczt::roles::signer::SpendAuthSignature>>, ErrorCode> {
    if request.pczts().len() != sighashes.len() {
        return Err(ErrorCode::Internal);
    }
    let mut all_signatures = Vec::with_capacity(request.pczts().len());
    for (pczt, sighash) in request.pczts().iter().cloned().zip(sighashes) {
        let signed = pczt::roles::low_level_signer::Signer::new(pczt)
            .sign_orchard_with::<CompactSignError, _>(|_, bundle, _| {
                sign_bundle(bundle, sighash, ask)
            })
            .and_then(|signer| {
                signer.sign_ironwood_with::<CompactSignError, _>(|_, bundle, _| {
                    sign_bundle(bundle, sighash, ask)
                })
            })
            .map_err(|_| ErrorCode::Internal)?
            .finish();
        all_signatures.push(extract_orchard_spend_auth_signatures(&signed));
    }
    Ok(all_signatures)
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

/// Derives the account's viewing keys, encoded for storage, from the seed in
/// a decrypted vault payload. Called only from the JNI entry point, at setup
/// and repair; all work runs on the secret thread.
pub(crate) fn derive_view_keys_from_payload(
    payload: Zeroizing<Vec<u8>>,
    account_index: u32,
) -> Result<EncodedViewKeys, ErrorCode> {
    secure_thread::run(move || {
        let seed = seed_from_vault_payload(&payload);
        drop(payload);
        derive_view_keys_with(seed?, account_index)
    })
}

fn derive_view_keys_with(
    seed: SecretSeed,
    account_index: u32,
) -> Result<EncodedViewKeys, ErrorCode> {
    // The stored keys are account 0's; the payload format says so.
    if account_index != 0 {
        return Err(ErrorCode::Account);
    }
    #[cfg(zigner_selftest)]
    crate::selftest::after_seed_derivation("viewkeys");
    let usk =
        UnifiedSpendingKey::from_seed(&Network::TestNetwork, seed.as_bytes(), AccountId::ZERO)
            .map_err(|_| ErrorCode::Internal)?;
    drop(seed);
    Ok(ViewKeys::from_fvk(&orchard::keys::FullViewingKey::from(usk.orchard())).encode())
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

    /// Reviews `cbor` without session keys. Tests never read the process-wide
    /// session, so they cannot affect one another.
    pub(crate) fn inspect(cbor: Vec<u8>) -> Result<BatchReview, String> {
        review_with(&cbor, None)
    }

    /// The review digest of an unlabelled review of the request with `digest`.
    pub(crate) fn unlabelled(digest: [u8; 32]) -> [u8; 32] {
        review_digest(&digest, None)
    }

    pub(crate) fn request(cbor: Vec<u8>, digest: [u8; 32], review: [u8; 32]) -> ReviewedRequest {
        ReviewedRequest {
            cbor,
            digest,
            review_digest: review,
        }
    }

    /// Signs `cbor` as the reviewed, unlabelled request with the fixture seed.
    pub(crate) fn sign_reviewed(cbor: Vec<u8>) -> Result<SignedBatch, ErrorCode> {
        let digest = digest_of(&cbor);
        sign_batch_with(request(cbor, digest, unlabelled(digest)), None, 0, || {
            Ok(SecretSeed::from_bytes(&SEED))
        })
    }

    /// Like [`sign_reviewed`], but fails the test if the seed is derived.
    fn sign_without_deriving(cbor: Vec<u8>, digest: [u8; 32]) -> ErrorCode {
        sign_batch_with(request(cbor, digest, unlabelled(digest)), None, 0, || {
            panic!("the seed must not be derived")
        })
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
            sign_batch_from_payload(
                cbor,
                digest,
                unlabelled(digest),
                Zeroizing::new(vec![0; 3]),
                0
            )
            .err(),
            Some(ErrorCode::Payload)
        );
    }

    mod output_policy {
        use super::*;
        use crate::test_fixtures::{build_pczt_with, sign_batch_cbor, ExtraOutput};

        #[test]
        fn shielded_only_request_is_reviewed_and_signed() {
            let cbor = sign_batch_cbor(vec![build_pczt_with(ExtraOutput::None)]);
            let review = inspect(cbor.clone()).unwrap();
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

            let error = inspect(cbor.clone()).unwrap_err();
            assert!(error.contains("transparent outputs"), "{error}");
            let digest = digest_of(&cbor);
            assert_eq!(sign_without_deriving(cbor, digest), ErrorCode::Policy);
        }

        #[test]
        fn sapling_output_is_rejected_before_review_and_signing() {
            let pczt = build_pczt_with(ExtraOutput::Sapling);
            assert!(!pczt.sapling().outputs().is_empty());
            let cbor = sign_batch_cbor(vec![pczt]);

            let error = inspect(cbor.clone()).unwrap_err();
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
            assert!(inspect(cbor.clone()).is_err());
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
            let review_a = inspect(a.clone()).unwrap();
            let review_b = inspect(b.clone()).unwrap();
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
                let review = inspect(cbor.clone()).unwrap();
                assert_eq!(review.request_id_hex, hex::encode(&id));
                assert_eq!(
                    sign_reviewed(cbor).unwrap().request_id_hex,
                    hex::encode(&id)
                );
            }
            let long = sign_batch_cbor_with_id(vec![build_pczt()], vec![b'x'; 256]);
            assert_eq!(
                inspect(long).unwrap_err(),
                "Vizor signing request id is too long."
            );
            let empty = sign_batch_cbor_with_id(vec![build_pczt()], Vec::new());
            assert!(inspect(empty).is_err());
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
            let review = inspect(cbor.clone()).unwrap();
            let signed = sign_reviewed(cbor.clone()).unwrap();
            let (total, new_signatures) = verify_response(&cbor, &signed.ur_parts);
            assert_eq!(total, signed.signature_count as usize);
            assert_eq!(
                new_signatures,
                (review.orchard_spend_count + review.ironwood_spend_count) as usize
            );
        }

        pub(super) fn verify_response(cbor: &[u8], parts: &[String]) -> (usize, usize) {
            let (request_envelope, request) = decode_batch(cbor).unwrap();
            let pczts = request.pczts();
            let result: ZcashBatchSigResult = decode_parts(parts).try_into().unwrap();
            assert_eq!(result.get_request_id(), request_envelope.get_request_id());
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
            (total, new_signatures)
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
                let (envelope, _) = decode_batch(&cbor).unwrap();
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
        while count < MAX_BATCH_MESSAGES && decode_batch(&batch(count + 1)).is_ok() {
            count += 1;
        }
        assert!(decode_batch(&batch(count + 1)).is_err());
        let cbor = batch(count);
        println!(
            "largest accepted batch: {count} transactions, {} B",
            cbor.len()
        );
        let keys = crate::view_keys::ViewKeys::from_fvk(&crate::test_fixtures::account_fvk());
        let labelled = review_with(&cbor, Some(keys.encode())).unwrap();
        assert!(labelled.labelled);
        let shown: [u8; 32] = hex::decode(&labelled.review_digest)
            .unwrap()
            .try_into()
            .unwrap();
        let unlabelled_cbor = cbor.clone();
        let sign = peak_stack_use(move || {
            let signed = sign_reviewed(unlabelled_cbor).unwrap();
            assert_eq!(signed.signature_count as usize, count);
        });
        // Labelled signing also derives the viewing keys and classifies every action.
        let session = keys.encode();
        let labelled_cbor = cbor.clone();
        let sign_labelled = peak_stack_use(move || {
            let digest = digest_of(&labelled_cbor);
            let signed = sign_batch_with(
                request(labelled_cbor, digest, shown),
                Some(session),
                0,
                || Ok(SecretSeed::from_bytes(&SEED)),
            )
            .unwrap();
            assert_eq!(signed.signature_count as usize, count);
        });
        let session = keys.encode();
        let label_review = peak_stack_use(move || {
            let reviewed = review_unlabelled(&cbor).unwrap();
            let keys = crate::view_keys::ViewKeys::parse(&session).unwrap();
            assert!(label(reviewed, &keys).labelled);
        });
        println!(
            "secret thread stack peak: export {export} B, sign {sign} B, \
             labelled sign {sign_labelled} B, labelling {label_review} B"
        );
        for peak in [export, sign, sign_labelled, label_review] {
            assert!(peak * 2 <= STACK_SIZE, "{peak}");
        }
    }

    /// The batch the device integration test signs after importing the public
    /// test mnemonic. Regenerate with `ZIGNER_WRITE_DEVICE_FIXTURE=1 cargo test`.
    #[test]
    fn mainnet_coin_type_is_refused_before_deriving_a_seed() {
        use crate::test_fixtures::{build_pczt, sign_batch_cbor};
        let wire = pczt::v2::Pczt::try_from(build_pczt()).unwrap();
        let mut fields = serde_json::to_value(wire).unwrap();
        fields["global"]["coin_type"] = zcash_protocol::constants::mainnet::COIN_TYPE.into();
        let mainnet: pczt::v2::Pczt = serde_json::from_value(fields).unwrap();
        let cbor = sign_batch_cbor(vec![pczt::Pczt::parse(&mainnet.serialize()).unwrap()]);
        let digest = digest_of(&cbor);
        assert_eq!(
            inspect(cbor.clone()).unwrap_err(),
            "This prototype signs testnet requests only."
        );
        assert!(matches!(
            sign_batch_with(request(cbor, digest, unlabelled(digest)), None, 0, || {
                panic!("a mainnet request must fail before seed derivation");
            }),
            Err(ErrorCode::Policy)
        ));
    }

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
        let review = inspect(cbor.clone()).unwrap();
        assert_eq!(review.request_id_hex, hex::encode(b"zigner-device-fixture"));
        let digest = digest_of(&cbor);
        let payload =
            Zeroizing::new(hex::decode(crate::test_fixtures::fixture_payload_hex()).unwrap());
        let signed = sign_batch_from_payload(cbor, digest, unlabelled(digest), payload, 0).unwrap();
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
        let cbor = hex::decode(batch).unwrap();
        let parts = encode_ur_parts(&cbor, "zcash-sign-batch").unwrap();
        if std::env::var_os("ZIGNER_PRINT_REQUEST_URS").is_some() {
            for part in &parts {
                println!("{part}");
            }
        } else {
            for part in parts {
                assert!(compact.contains(&part));
            }
        }
    }

    #[test]
    fn scanner_rejects_unrelated_ur_types() {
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
            let review_error = inspect(cbor.clone()).unwrap_err();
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
                kind: OutputKind::Unlabelled,
                memo_kind: MemoKind::None,
                memo: String::new(),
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
            assert_honest_review(&inspect(cbor.clone()).unwrap());
            assert!(sign_reviewed(cbor).is_ok());
        }

        #[test]
        fn honest_compact_vizor_request_is_reviewed_and_signed() {
            let pczt = vizor_compact_view(build_pczt());
            let cbor = sign_batch_cbor(vec![pczt]);
            assert_honest_review(&inspect(cbor.clone()).unwrap());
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

            let review = inspect(cbor.clone()).unwrap();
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
                let review = inspect(sign_batch_cbor(vec![pczt])).unwrap();
                assert_eq!(review.fee_zat, FEE);
                assert!(!review.high_fee);
                assert!(!review.warnings.iter().any(|w| w.contains("high fee")));
            }
        }

        #[test]
        fn batch_fee_and_outputs_sum_across_transactions() {
            let cbor = sign_batch_cbor(vec![
                build_pczt(),
                vizor_compact_view(build_pczt()),
                build_pczt(),
            ]);
            let review = inspect(cbor).unwrap();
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
            let review = inspect(cbor.clone()).unwrap();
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
                let error = inspect(cbor.clone()).unwrap_err();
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
            assert_eq!(zip317_conventional_fee(0), 10_000);
            assert_eq!(zip317_conventional_fee(4), 20_000);
            assert!(!fee_is_high(20_000, 10_000));
            assert!(fee_is_high(20_001, 10_000));
            assert!(!fee_is_high(MAX_MONEY, u64::MAX));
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

    /// Memos are decrypted from the note ciphertext the signature commits to.
    mod memos {
        use std::str::FromStr;

        use zcash_protocol::memo::{Memo, MemoBytes};

        use super::*;
        use crate::test_fixtures::{
            build_pczt, build_pczt_with_memo, sign_batch_cbor, tamper_payee_ciphertext,
            vizor_compact_view, PAYMENT_VALUE,
        };

        fn payee(review: &BatchReview) -> &ReviewedOutput {
            review
                .outputs
                .iter()
                .find(|output| output.value_zat == PAYMENT_VALUE)
                .expect("the payment is listed")
        }

        fn text(memo: &str) -> MemoBytes {
            MemoBytes::from(&Memo::from_str(memo).unwrap())
        }

        #[test]
        fn a_text_memo_is_shown_and_change_has_none() {
            let message = "Invoice 42 · thanks!\nSecond line";
            for pczt in [
                build_pczt_with_memo(text(message)),
                vizor_compact_view(build_pczt_with_memo(text(message))),
            ] {
                let review = review_with(&sign_batch_cbor(vec![pczt]), None).unwrap();
                assert_eq!(payee(&review).memo_kind, MemoKind::Text);
                assert_eq!(payee(&review).memo, message);
                for output in review
                    .outputs
                    .iter()
                    .filter(|o| o.value_zat != PAYMENT_VALUE)
                {
                    assert_eq!(output.memo_kind, MemoKind::None);
                    assert!(output.memo.is_empty());
                }
            }
        }

        #[test]
        fn an_empty_memo_is_none() {
            let review = review_with(&sign_batch_cbor(vec![build_pczt()]), None).unwrap();
            assert_eq!(payee(&review).memo_kind, MemoKind::None);
            assert!(payee(&review).memo.is_empty());
        }

        #[test]
        fn binary_memos_are_shown_as_hex_without_padding() {
            let mut bytes = [0u8; 512];
            bytes[..4].copy_from_slice(&[0xff, 0x01, 0x02, 0x03]);
            let memo = MemoBytes::from_bytes(&bytes).unwrap();
            let review =
                review_with(&sign_batch_cbor(vec![build_pczt_with_memo(memo)]), None).unwrap();
            assert_eq!(payee(&review).memo_kind, MemoKind::Binary);
            assert_eq!(payee(&review).memo, "ff010203");
        }

        #[test]
        fn memo_parsing_follows_zip_302() {
            let mut bytes = [0u8; 512];
            bytes[0] = 0xf6;
            assert_eq!(DisplayedMemo::parse(&bytes), DisplayedMemo::NONE);
            // A future format.
            bytes[0] = 0xf5;
            assert_eq!(DisplayedMemo::parse(&bytes).kind, MemoKind::Binary);
            assert_eq!(DisplayedMemo::parse(&bytes).text, "f5");
            // Not valid UTF-8, though it starts like text.
            bytes[..2].copy_from_slice(&[0x61, 0xc3]);
            assert_eq!(DisplayedMemo::parse(&bytes).kind, MemoKind::Binary);
            // Text.
            let mut text = [0u8; 512];
            text[..2].copy_from_slice(b"hi");
            assert_eq!(
                DisplayedMemo::parse(&text),
                DisplayedMemo {
                    kind: MemoKind::Text,
                    text: "hi".to_owned()
                }
            );
        }

        /// A coordinator cannot show one memo and sign another: the memo is
        /// read from the ciphertext the sighash covers, and a ciphertext
        /// that does not hold the committed note is refused.
        #[test]
        fn a_ciphertext_that_does_not_decrypt_is_refused() {
            let pczt = tamper_payee_ciphertext(build_pczt_with_memo(text("pay me")));
            let error = review_with(&sign_batch_cbor(vec![pczt]), None).unwrap_err();
            assert!(
                error.contains("note ciphertext that does not hold its committed note"),
                "{error}"
            );
        }
    }

    /// Change detection: labels come only from this signer's own keys, and
    /// a signature exists only if the labels shown equal those the seed gives.
    mod labels {
        use orchard::keys::{FullViewingKey, Scope};

        use super::*;
        use crate::test_fixtures::{
            account_fvk, build_migration_pczt, build_pczt, build_pczt_paying, build_pczt_with,
            foreign_fvk, other_account_fvk, sign_batch_cbor, vizor_compact_view, ExtraOutput,
            CHANGE_VALUE, FEE, MIGRATED_VALUE, PAYMENT_VALUE,
        };

        fn keys_of(fvk: &FullViewingKey) -> EncodedViewKeys {
            ViewKeys::from_fvk(fvk).encode()
        }

        fn own_keys() -> EncodedViewKeys {
            keys_of(&account_fvk())
        }

        fn review(cbor: &[u8], keys: EncodedViewKeys) -> BatchReview {
            review_with(cbor, Some(keys)).unwrap()
        }

        fn hex32(hex: &str) -> [u8; 32] {
            hex::decode(hex).unwrap().try_into().unwrap()
        }

        /// Signs `cbor` as reviewed with `review`'s digest.
        fn sign_shown(
            cbor: Vec<u8>,
            shown: &str,
            session: Option<EncodedViewKeys>,
        ) -> Result<SignedBatch, ErrorCode> {
            let digest = digest_of(&cbor);
            sign_batch_with(request(cbor, digest, hex32(shown)), session, 0, || {
                Ok(SecretSeed::from_bytes(&SEED))
            })
        }

        /// Like [`sign_shown`], but fails the test if the seed is derived.
        fn refused_without_deriving(
            cbor: Vec<u8>,
            digest: [u8; 32],
            shown: [u8; 32],
            session: Option<EncodedViewKeys>,
        ) -> ErrorCode {
            sign_batch_with(request(cbor, digest, shown), session, 0, || {
                panic!("the seed must not be derived")
            })
            .err()
            .unwrap()
        }

        fn kinds(review: &BatchReview) -> Vec<(u64, OutputKind)> {
            let mut kinds = review
                .outputs
                .iter()
                .map(|output| (output.value_zat, output.kind))
                .collect::<Vec<_>>();
            kinds.sort_by_key(|(value, _)| *value);
            kinds
        }

        #[test]
        fn honest_request_is_labelled_and_signs() {
            for pczt in [build_pczt(), vizor_compact_view(build_pczt())] {
                let cbor = sign_batch_cbor(vec![pczt]);
                let review = review(&cbor, own_keys());
                assert!(review.labelled);
                assert_eq!(
                    kinds(&review),
                    [
                        (PAYMENT_VALUE, OutputKind::SentToOthers),
                        (CHANGE_VALUE, OutputKind::Change)
                    ]
                );
                assert_eq!(review.sent_total_zat, PAYMENT_VALUE);
                assert_eq!(review.change_total_zat, CHANGE_VALUE);
                assert_eq!(review.own_address_total_zat, 0);
                assert_eq!(review.fee_zat, FEE);
                assert_eq!(review.warnings.len(), 1);
                // With and without the session keys at signing.
                let shown = review.review_digest.clone();
                assert!(sign_shown(cbor.clone(), &shown, Some(own_keys())).is_ok());
                assert!(sign_shown(cbor, &shown, None).is_ok());
            }
        }

        #[test]
        fn own_external_address_is_labelled_own_not_sent() {
            for index in [0u32, 7] {
                let own = account_fvk().address_at(index, Scope::External);
                let cbor = sign_batch_cbor(vec![build_pczt_paying(own)]);
                let review = review(&cbor, own_keys());
                assert_eq!(review.sent_total_zat, 0);
                assert_eq!(review.own_address_total_zat, PAYMENT_VALUE);
                assert_eq!(review.change_total_zat, CHANGE_VALUE);
                assert!(sign_shown(cbor, &review.review_digest, Some(own_keys())).is_ok());
            }
        }

        /// The safe direction: another account of the same seed is shown as sent.
        #[test]
        fn another_account_of_the_same_seed_is_sent() {
            let other = other_account_fvk().address_at(0u32, Scope::External);
            let cbor = sign_batch_cbor(vec![build_pczt_paying(other)]);
            let review = review(&cbor, own_keys());
            assert_eq!(review.sent_total_zat, PAYMENT_VALUE);
            assert_eq!(review.own_address_total_zat, 0);
        }

        /// Vizor's common case: nothing leaves the account.
        #[test]
        fn migration_to_own_address_sends_nothing() {
            let own = account_fvk().address_at(0u32, Scope::External);
            for pczt in [build_migration_pczt(own), vizor_compact_view_any(own)] {
                let cbor = sign_batch_cbor(vec![pczt]);
                let review = review(&cbor, own_keys());
                assert_eq!(review.sent_total_zat, 0);
                assert_eq!(review.own_address_total_zat, MIGRATED_VALUE);
                assert_eq!(review.fee_zat, FEE);
                assert_eq!(
                    review.outputs,
                    [ReviewedOutput {
                        transaction: 1,
                        ironwood: true,
                        value_zat: MIGRATED_VALUE,
                        address: review.outputs[0].address.clone(),
                        kind: OutputKind::OwnAddress,
                        memo_kind: MemoKind::None,
                        memo: String::new(),
                    }]
                );
                assert!(review.hidden_zero_value_outputs >= 2);
                assert_eq!(review.orchard_spend_count, 1);
                assert_eq!(review.warnings.len(), 1, "{:?}", review.warnings);
                assert!(sign_shown(cbor, &review.review_digest, Some(own_keys())).is_ok());
            }
        }

        /// The migration fixture in Vizor's compact view.
        fn vizor_compact_view_any(recipient: orchard::Address) -> pczt::Pczt {
            vizor_compact_view(build_migration_pczt(recipient))
        }

        /// The integration batch pairs a compact Orchard migration with the original payment.
        #[test]
        fn mixed_device_fixture_checks_both_pools() {
            use crate::test_fixtures::sign_batch_cbor_with_id;
            const ID: &[u8] = b"zigner-device-mixed";
            let path = concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../test_vectors/mixed_batch_fixture.hex"
            );
            if std::env::var_os("ZIGNER_WRITE_MIXED_DEVICE_FIXTURE").is_some() {
                let payment = hex::decode(
                    include_str!("../../../test_vectors/sign_batch_fixture.hex").trim(),
                )
                .unwrap();
                let (_, payment) = decode_batch(&payment).unwrap();
                let own = account_fvk().address_at(0u32, Scope::External);
                let batch = sign_batch_cbor_with_id(
                    vec![payment.pczts()[0].clone(), vizor_compact_view_any(own)],
                    ID.to_vec(),
                );
                std::fs::write(path, hex::encode(&batch) + "\n").unwrap();
                for part in encode_ur_parts(&batch, "zcash-sign-batch").unwrap() {
                    println!("{part}");
                }
            }
            let cbor = hex::decode(std::fs::read_to_string(path).unwrap().trim()).unwrap();
            let review = review(&cbor, own_keys());
            assert_eq!(review.request_id_hex, hex::encode(ID));
            assert_eq!(
                (review.orchard_spend_count, review.ironwood_spend_count),
                (1, 1)
            );
            assert_eq!(review.sent_total_zat, PAYMENT_VALUE);
            assert_eq!(review.change_total_zat, CHANGE_VALUE);
            assert_eq!(review.own_address_total_zat, MIGRATED_VALUE);
            assert_eq!(review.fee_zat, 2 * FEE);
            let signed = sign_shown(cbor.clone(), &review.review_digest, Some(own_keys())).unwrap();
            assert_eq!(signed.signature_count, 2);
            assert_eq!(
                super::signatures::verify_response(&cbor, &signed.ur_parts),
                (2, 2)
            );
            if let Some(response_path) = std::env::var_os("ZIGNER_DEVICE_RESPONSE_FILE") {
                #[derive(serde::Deserialize)]
                #[serde(rename_all = "camelCase")]
                struct DeviceResponse {
                    request_id_hex: String,
                    ur_parts: Vec<String>,
                }

                let response_file = std::fs::read(response_path).unwrap();
                assert!(response_file.len() <= 1024 * 1024);
                let response: DeviceResponse = serde_json::from_slice(&response_file).unwrap();
                assert_eq!(response.request_id_hex, hex::encode(ID));
                assert_eq!(
                    super::signatures::verify_response(&cbor, &response.ur_parts),
                    (2, 2)
                );
                println!("Verified both spend signatures from the isolated device response.");
            }
            if std::env::var_os("ZIGNER_WRITE_MIXED_DEVICE_FIXTURE").is_none() {
                let dart = include_str!("../../../integration_test/vault_fixtures.dart");
                let compact = dart.replace(['\'', '\n', ' ', ','], "");
                assert!(dart.contains(&hex::encode(ID)));
                for part in encode_ur_parts(&cbor, "zcash-sign-batch").unwrap() {
                    assert!(compact.contains(&part));
                }
            }
        }

        #[test]
        fn migration_to_another_wallet_is_sent() {
            let foreign = foreign_fvk().address_at(0u32, Scope::External);
            let cbor = sign_batch_cbor(vec![build_migration_pczt(foreign)]);
            let review = review(&cbor, own_keys());
            assert_eq!(review.sent_total_zat, MIGRATED_VALUE);
            // An Ironwood payment is ordinary: no Orchard-pool warning.
            assert!(!review.warnings.iter().any(|w| w.contains("Orchard-pool")));
        }

        #[test]
        fn batch_totals_sum_across_transactions() {
            let own = account_fvk().address_at(0u32, Scope::External);
            let cbor = sign_batch_cbor(vec![
                build_pczt(),
                vizor_compact_view(build_pczt()),
                build_migration_pczt(own),
            ]);
            let review = review(&cbor, own_keys());
            assert_eq!(review.sent_total_zat, 2 * PAYMENT_VALUE);
            assert_eq!(review.change_total_zat, 2 * CHANGE_VALUE);
            assert_eq!(review.own_address_total_zat, MIGRATED_VALUE);
            assert_eq!(review.fee_zat, 3 * FEE);
            assert_eq!(
                review.sent_total_zat + review.change_total_zat + review.own_address_total_zat,
                review.visible_output_total_zat
            );
            assert!(sign_shown(cbor, &review.review_digest, None).is_ok());
        }

        #[test]
        fn unlabelled_review_reports_no_class_totals() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            let review = review_with(&cbor, None).unwrap();
            assert!(!review.labelled);
            assert!(review
                .outputs
                .iter()
                .all(|output| output.kind == OutputKind::Unlabelled));
            assert_eq!(
                (
                    review.sent_total_zat,
                    review.own_address_total_zat,
                    review.change_total_zat
                ),
                (0, 0, 0)
            );
            assert_eq!(review.fee_zat, FEE);
            assert_eq!(
                review.review_digest,
                hex::encode(unlabelled(digest_of(&cbor)))
            );
        }

        /// Zero-value actions are hidden from the list but still classified
        /// and hashed, and the mode is part of the digest.
        #[test]
        fn every_action_and_the_mode_are_in_the_digest() {
            let cbor = sign_batch_cbor(vec![build_pczt_with(ExtraOutput::ZeroValue)]);
            let reviewed = review_unlabelled(&cbor).unwrap();
            assert_eq!(reviewed.review.hidden_zero_value_outputs, 1);
            let keys = ViewKeys::from_fvk(&account_fvk());
            let mut all = classes(&reviewed.recipients, &keys);
            let ironwood_actions = reviewed.recipients[0].ironwood.len();
            assert_eq!(all[0][1].len(), ironwood_actions);
            assert!(ironwood_actions > reviewed.review.outputs.len());
            let labelled = review_digest(&reviewed.request_digest, Some(&all));
            assert_ne!(labelled, review_digest(&reviewed.request_digest, None));
            assert_eq!(
                hex::encode(labelled),
                label(review_unlabelled(&cbor).unwrap(), &keys).review_digest
            );
            // Flipping any single class, a hidden one included, changes it.
            for index in 0..ironwood_actions {
                let original = all[0][1][index];
                all[0][1][index] = if original == Class::Change {
                    Class::NotThisAccount
                } else {
                    Class::Change
                };
                assert_ne!(
                    review_digest(&reviewed.request_digest, Some(&all)),
                    labelled
                );
                all[0][1][index] = original;
            }
        }

        /// N1: an attacker who controls the stored viewing keys can make its
        /// own address read as change, but nothing is signed.
        #[test]
        fn attacker_address_labelled_change_is_never_signed() {
            let attacker = foreign_fvk();
            let cbor = sign_batch_cbor(vec![build_pczt_paying(
                attacker.address_at(0u32, Scope::Internal),
            )]);
            let review = review(&cbor, keys_of(&attacker));
            let payee = review
                .outputs
                .iter()
                .find(|output| output.value_zat == PAYMENT_VALUE)
                .unwrap();
            assert_eq!(payee.kind, OutputKind::Change);
            for session in [Some(keys_of(&attacker)), None] {
                assert_eq!(
                    sign_shown(cbor.clone(), &review.review_digest, session).err(),
                    Some(ErrorCode::Review)
                );
            }
        }

        #[test]
        fn stale_keys_from_another_account_are_refused() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            let stale = keys_of(&other_account_fvk());
            let review = review(&cbor, stale.clone());
            assert_eq!(review.change_total_zat, 0);
            assert_eq!(review.sent_total_zat, PAYMENT_VALUE + CHANGE_VALUE);
            assert_eq!(
                sign_shown(cbor, &review.review_digest, Some(stale)).err(),
                Some(ErrorCode::Review)
            );
        }

        #[test]
        fn garbage_review_digest_is_refused_without_deriving() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            let digest = digest_of(&cbor);
            assert_eq!(
                refused_without_deriving(cbor, digest, [0x5a; 32], Some(own_keys())),
                ErrorCode::Review
            );
        }

        /// Without session keys, a labelled digest is checked after derivation.
        #[test]
        fn labelled_digest_without_session_keys_is_checked_after_derivation() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            let review = review(&cbor, own_keys());
            assert!(sign_shown(cbor.clone(), &review.review_digest, None).is_ok());
            assert_eq!(
                sign_shown(cbor, &hex::encode([0x5a; 32]), None).err(),
                Some(ErrorCode::Review)
            );
        }

        #[test]
        fn unlabelled_digest_signs_even_with_session_keys() {
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            let unlabelled_review = review_with(&cbor, None).unwrap();
            let labelled_review = review(&cbor, own_keys());
            assert_ne!(
                unlabelled_review.review_digest,
                labelled_review.review_digest
            );
            assert!(sign_shown(cbor, &unlabelled_review.review_digest, Some(own_keys())).is_ok());
        }

        /// The request digest is still checked first, before labels.
        #[test]
        fn bytes_digest_check_still_runs_first() {
            let a = sign_batch_cbor(vec![build_pczt()]);
            let b = sign_batch_cbor(vec![build_pczt()]);
            let shown = hex32(&review(&b, own_keys()).review_digest);
            assert_eq!(
                refused_without_deriving(b, digest_of(&a), shown, Some(own_keys())),
                ErrorCode::Digest
            );
        }

        #[test]
        fn derived_blob_matches_the_account_keys() {
            let payload =
                Zeroizing::new(hex::decode(crate::test_fixtures::fixture_payload_hex()).unwrap());
            let derived = derive_view_keys_from_payload(payload, 0).unwrap();
            assert_eq!(derived, own_keys());
            assert_eq!(
                derive_view_keys_with(SecretSeed::from_bytes(&SEED), 1).err(),
                Some(ErrorCode::Account)
            );
        }

        /// The FRB entry point reads the process-wide session.
        #[test]
        fn inspect_reads_the_session_until_cleared() {
            let _guard = crate::view_keys::tests::lock_session();
            let cbor = sign_batch_cbor(vec![build_pczt()]);
            view_keys::load(&own_keys()).unwrap();
            assert!(inspect_vizor_batch(cbor.clone()).unwrap().labelled);
            clear_review_session();
            assert!(!inspect_vizor_batch(cbor).unwrap().labelled);
        }
    }
}
