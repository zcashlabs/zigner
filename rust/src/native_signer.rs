//! JNI entry points for the Android vault (Kotlin `NativeSigner`).
//!
//! Kotlin passes the decrypted vault payload straight here, so the seed never
//! reaches Flutter. The natives are bound eagerly by `RegisterNatives` in
//! `JNI_OnLoad`: a missing or mismatched method fails `System.loadLibrary`
//! (as `UnsatisfiedLinkError`) at Kotlin's readiness probe, before any prompt.
//!
//! JNI discipline: the non-secret inputs are read and bounded first, then the
//! payload is copied into a wiped buffer and the Java array is zeroed, and only
//! then does the secret thread start. `JNIEnv` never enters that thread, and
//! all Java objects are created after it has been joined. Failures cross the
//! boundary only as an `IllegalStateException` whose message is one
//! [`ErrorCode`]; if a Java exception is already pending, no further JNI call
//! is made and it propagates as is.

use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};

use jni::objects::{JByteArray, JClass, JObject};
use jni::sys::{jbyte, jbyteArray, jint, jobjectArray, jsize, JNI_ERR, JNI_VERSION_1_6};
use jni::{JNIEnv, JavaVM, NativeMethod};
use zeroize::Zeroizing;

use crate::api::vizor::{
    derive_view_keys_from_payload, export_account_from_payload, sign_batch_from_payload,
    MAX_BATCH_CBOR_BYTES,
};
use crate::bip39_seed::MAX_PAYLOAD_BYTES;
use crate::error_code::ErrorCode;
use crate::runtime_init;
use crate::view_keys::{self, VIEW_KEYS_BYTES};

/// The native interface version Kotlin requires (`BuildConfig.EXPECTED_NATIVE_ABI`).
const ABI_VERSION: jint = 2;
/// Set in libraries built with self-test hooks; never accepted by ordinary builds.
const SELFTEST_FLAG: jint = 0x100;

const NATIVE_SIGNER_CLASS: &str = "org/zcash/airgap/airgapped_zcash_signer/NativeSigner";
const SIGN_BATCH_SIGNATURE: &str = if cfg!(zigner_selftest_bad_registration) {
    // Deliberately wrong: exercises the fail-closed readiness probe.
    "([B[B[BI)[Ljava/lang/String;"
} else {
    "([B[B[B[BI)[Ljava/lang/String;"
};

type AbiVersionFn = extern "system" fn(JNIEnv, JClass) -> jint;
type ExportFn = extern "system" fn(JNIEnv, JClass, JByteArray, jint) -> jobjectArray;
type SignFn = extern "system" fn(
    JNIEnv,
    JClass,
    JByteArray,
    JByteArray,
    JByteArray,
    JByteArray,
    jint,
) -> jobjectArray;
type DeriveViewKeysFn = extern "system" fn(JNIEnv, JClass, JByteArray, jint) -> jbyteArray;
type LoadViewKeysFn = extern "system" fn(JNIEnv, JClass, JByteArray);
type ClearViewKeysFn = extern "system" fn(JNIEnv, JClass);

#[no_mangle]
pub extern "system" fn JNI_OnLoad(vm: *mut jni::sys::JavaVM, _: *mut c_void) -> jint {
    let registered = catch_unwind(|| {
        runtime_init::init();
        // SAFETY: the JVM passes a valid `JavaVM` pointer to `JNI_OnLoad`.
        let vm = unsafe { JavaVM::from_raw(vm) }.ok()?;
        let mut env = vm.get_env().ok()?;
        if register(&mut env).is_ok() {
            return Some(());
        }
        // For example a `NoSuchMethodError` from a mismatched descriptor.
        if env.exception_check().unwrap_or(false) {
            let _ = env.exception_clear();
        }
        None
    });
    match registered {
        Ok(Some(())) => JNI_VERSION_1_6,
        _ => JNI_ERR,
    }
}

fn register(env: &mut JNIEnv) -> jni::errors::Result<()> {
    let class = env.find_class(NATIVE_SIGNER_CLASS)?;
    env.register_native_methods(
        &class,
        &[
            NativeMethod {
                name: "abiVersion".into(),
                sig: "()I".into(),
                fn_ptr: (abi_version as AbiVersionFn) as *mut c_void,
            },
            NativeMethod {
                name: "exportAccount".into(),
                sig: "([BI)[Ljava/lang/String;".into(),
                fn_ptr: (export_account as ExportFn) as *mut c_void,
            },
            NativeMethod {
                name: "signBatch".into(),
                sig: SIGN_BATCH_SIGNATURE.into(),
                fn_ptr: (sign_batch as SignFn) as *mut c_void,
            },
            NativeMethod {
                name: "deriveViewKeys".into(),
                sig: "([BI)[B".into(),
                fn_ptr: (derive_view_keys as DeriveViewKeysFn) as *mut c_void,
            },
            NativeMethod {
                name: "loadViewKeys".into(),
                sig: "([B)V".into(),
                fn_ptr: (load_view_keys as LoadViewKeysFn) as *mut c_void,
            },
            NativeMethod {
                name: "clearViewKeys".into(),
                sig: "()V".into(),
                fn_ptr: (clear_view_keys as ClearViewKeysFn) as *mut c_void,
            },
        ],
    )?;
    #[cfg(zigner_selftest)]
    crate::selftest::register(env)?;
    Ok(())
}

extern "system" fn abi_version(_: JNIEnv, _: JClass) -> jint {
    let selftest = cfg!(any(zigner_selftest, zigner_selftest_bad_registration));
    ABI_VERSION | if selftest { SELFTEST_FLAG } else { 0 }
}

extern "system" fn export_account(
    mut env: JNIEnv,
    _: JClass,
    payload: JByteArray,
    account: jint,
) -> jobjectArray {
    guard(&mut env, std::ptr::null_mut(), |env| {
        let account = u32::try_from(account).map_err(|_| Failure::Code(ErrorCode::Account))?;
        let payload = take_payload(env, &payload)?;
        let parts = export_account_from_payload(payload, account).map_err(Failure::Code)?;
        string_array(env, &parts)
    })
}

extern "system" fn sign_batch(
    mut env: JNIEnv,
    _: JClass,
    payload: JByteArray,
    cbor: JByteArray,
    digest: JByteArray,
    review_digest: JByteArray,
    account: jint,
) -> jobjectArray {
    guard(&mut env, std::ptr::null_mut(), |env| {
        let account = u32::try_from(account).map_err(|_| Failure::Code(ErrorCode::Account))?;
        let cbor = read_bounded(env, &cbor, 1, MAX_BATCH_CBOR_BYTES, ErrorCode::Policy)?;
        let digest: [u8; 32] = read_bounded(env, &digest, 32, 32, ErrorCode::Digest)?
            .try_into()
            .map_err(|_| Failure::Code(ErrorCode::Digest))?;
        let review_digest: [u8; 32] = read_bounded(env, &review_digest, 32, 32, ErrorCode::Review)?
            .try_into()
            .map_err(|_| Failure::Code(ErrorCode::Review))?;
        let payload = take_payload(env, &payload)?;
        let signed = sign_batch_from_payload(cbor, digest, review_digest, payload, account)
            .map_err(Failure::Code)?;
        let mut items = Vec::with_capacity(signed.ur_parts.len() + 2);
        items.push(signed.request_id_hex);
        items.push(signed.signature_count.to_string());
        items.extend(signed.ur_parts);
        string_array(env, &items)
    })
}

/// Derives account 0's viewing keys from the vault payload (at setup and
/// repair). Returns the encoded keys; the Rust copy is wiped on drop.
extern "system" fn derive_view_keys(
    mut env: JNIEnv,
    _: JClass,
    payload: JByteArray,
    account: jint,
) -> jbyteArray {
    guard(&mut env, std::ptr::null_mut(), |env| {
        let account = u32::try_from(account).map_err(|_| Failure::Code(ErrorCode::Account))?;
        let payload = take_payload(env, &payload)?;
        let keys = derive_view_keys_from_payload(payload, account).map_err(Failure::Code)?;
        env.byte_array_from_slice(&keys)
            .map(|array| array.into_raw())
            .map_err(|_| jni_failure(env))
    })
}

/// Loads decrypted viewing keys into the unlocked session, then zeroes the
/// Java array. A malformed blob fails with `E_VIEWKEYS` and changes nothing.
extern "system" fn load_view_keys(mut env: JNIEnv, _: JClass, blob: JByteArray) {
    guard(&mut env, (), |env| {
        let blob = take_secret(
            env,
            &blob,
            VIEW_KEYS_BYTES,
            VIEW_KEYS_BYTES,
            ErrorCode::ViewKeys,
        )?;
        view_keys::load(&blob).map_err(Failure::Code)
    })
}

extern "system" fn clear_view_keys(_: JNIEnv, _: JClass) {
    // Never throws: clearing must always be possible.
    let _ = catch_unwind(view_keys::clear);
}

enum Failure {
    /// Throw an `IllegalStateException` with this code.
    Code(ErrorCode),
    /// A Java exception is pending; make no further JNI calls.
    Pending,
}

/// Classifies a failed JNI call.
fn jni_failure(env: &JNIEnv) -> Failure {
    match env.exception_check() {
        Ok(false) => Failure::Code(ErrorCode::Internal),
        _ => Failure::Pending,
    }
}

/// Runs a native's body; on failure, throws its code (unless a Java exception
/// is already pending) and returns `failed`.
fn guard<'local, T>(
    env: &mut JNIEnv<'local>,
    failed: T,
    body: impl FnOnce(&mut JNIEnv<'local>) -> Result<T, Failure>,
) -> T {
    let failure = match catch_unwind(AssertUnwindSafe(|| body(env))) {
        Ok(Ok(value)) => return value,
        Ok(Err(failure)) => failure,
        Err(_) => Failure::Code(ErrorCode::Internal),
    };
    if let Failure::Code(code) = failure {
        if matches!(env.exception_check(), Ok(false)) {
            let _ = env.throw_new("java/lang/IllegalStateException", code.as_str());
        }
    }
    failed
}

/// Copies a non-secret byte array whose length must be within `min..=max`.
fn read_bounded(
    env: &JNIEnv,
    array: &JByteArray,
    min: usize,
    max: usize,
    invalid: ErrorCode,
) -> Result<Vec<u8>, Failure> {
    if array.is_null() {
        return Err(Failure::Code(invalid));
    }
    let length = env.get_array_length(array).map_err(|_| jni_failure(env))?;
    let length = usize::try_from(length)
        .ok()
        .filter(|length| (min..=max).contains(length))
        .ok_or(Failure::Code(invalid))?;
    let mut bytes = vec![0u8; length];
    read_bytes(env, array, &mut bytes)?;
    Ok(bytes)
}

/// Copies the vault payload into a wiped buffer, then zeroes the Java array.
fn take_payload(env: &JNIEnv, array: &JByteArray) -> Result<Zeroizing<Vec<u8>>, Failure> {
    take_secret(env, array, 1, MAX_PAYLOAD_BYTES, ErrorCode::Payload)
}

/// Copies a secret byte array, whose length must be within `min..=max`, into
/// a wiped buffer, then zeroes the Java array.
fn take_secret(
    env: &JNIEnv,
    array: &JByteArray,
    min: usize,
    max: usize,
    invalid: ErrorCode,
) -> Result<Zeroizing<Vec<u8>>, Failure> {
    const MAX_SECRET_BYTES: usize = if MAX_PAYLOAD_BYTES > VIEW_KEYS_BYTES {
        MAX_PAYLOAD_BYTES
    } else {
        VIEW_KEYS_BYTES
    };
    if array.is_null() {
        return Err(Failure::Code(invalid));
    }
    let length = env.get_array_length(array).map_err(|_| jni_failure(env))?;
    let length = usize::try_from(length)
        .ok()
        .filter(|length| (min..=max.min(MAX_SECRET_BYTES)).contains(length))
        .ok_or(Failure::Code(invalid))?;
    let mut payload = Zeroizing::new(vec![0u8; length]);
    read_bytes(env, array, &mut payload)?;
    let zeros = [0 as jbyte; MAX_SECRET_BYTES];
    env.set_byte_array_region(array, 0, &zeros[..length])
        .map_err(|_| jni_failure(env))?;
    Ok(payload)
}

fn read_bytes(env: &JNIEnv, array: &JByteArray, bytes: &mut [u8]) -> Result<(), Failure> {
    // SAFETY: `i8` and `u8` have the same layout and every bit pattern is valid.
    let region =
        unsafe { std::slice::from_raw_parts_mut(bytes.as_mut_ptr().cast::<jbyte>(), bytes.len()) };
    env.get_byte_array_region(array, 0, region)
        .map_err(|_| jni_failure(env))
}

fn string_array(env: &mut JNIEnv, items: &[String]) -> Result<jobjectArray, Failure> {
    #[cfg(zigner_selftest)]
    if crate::selftest::take_pending_oom() {
        let _ = env.throw_new("java/lang/OutOfMemoryError", "Zigner self-test");
        return Err(Failure::Pending);
    }
    let length = jsize::try_from(items.len()).map_err(|_| Failure::Code(ErrorCode::Internal))?;
    let array = env
        .new_object_array(length, "java/lang/String", JObject::null())
        .map_err(|_| jni_failure(env))?;
    for (index, item) in items.iter().enumerate() {
        let string = env.new_string(item).map_err(|_| jni_failure(env))?;
        env.set_object_array_element(&array, index as jsize, &string)
            .map_err(|_| jni_failure(env))?;
        env.delete_local_ref(string).map_err(|_| jni_failure(env))?;
    }
    Ok(array.into_raw())
}
