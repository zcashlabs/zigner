//! Self-test hooks, compiled only with `--cfg zigner_selftest` into the
//! isolated `.vault_test` debug application (see `tool/vault_selftest.sh`).
//! `lib.rs` refuses to compile them into an optimized library, and Gradle
//! refuses to build any other variant with the cfg.

use std::ffi::c_void;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use jni::objects::JClass;
use jni::sys::{jint, jlong};
use jni::{JNIEnv, NativeMethod};

const FAULTS_CLASS: &str = "org/zcash/airgap/airgapped_zcash_signer/NativeFaults";
/// A marker that must never appear in the UI or in logcat.
const PANIC_MARKER: &str = "zigner-selftest-panic-marker";
const CHECKPOINT_TIMEOUT: Duration = Duration::from_secs(120);

const FAULT_NONE: jint = 0;
const FAULT_PENDING_OOM: jint = 1;
const FAULT_PANIC: jint = 2;
const FAULT_CHECKPOINT: jint = 3;

static FAULT: AtomicI32 = AtomicI32::new(FAULT_NONE);
/// The checkpoint being held: its nonce and whether the scanner released it.
static CHECKPOINT: Mutex<Option<(i64, bool)>> = Mutex::new(None);
static RELEASED: Condvar = Condvar::new();

type SetFaultFn = extern "system" fn(JNIEnv, JClass, jint);
type CheckpointDoneFn = extern "system" fn(JNIEnv, JClass, jlong);

pub(crate) fn register(env: &mut JNIEnv) -> jni::errors::Result<()> {
    let class = env.find_class(FAULTS_CLASS)?;
    env.register_native_methods(
        &class,
        &[
            NativeMethod {
                name: "setFault".into(),
                sig: "(I)V".into(),
                fn_ptr: (set_fault as SetFaultFn) as *mut c_void,
            },
            NativeMethod {
                name: "checkpointDone".into(),
                sig: "(J)V".into(),
                fn_ptr: (checkpoint_done as CheckpointDoneFn) as *mut c_void,
            },
        ],
    )
}

extern "system" fn set_fault(_: JNIEnv, _: JClass, fault: jint) {
    FAULT.store(fault, Ordering::SeqCst);
}

extern "system" fn checkpoint_done(_: JNIEnv, _: JClass, nonce: jlong) {
    if let Ok(mut checkpoint) = CHECKPOINT.lock() {
        if let Some((held, released)) = checkpoint.as_mut() {
            if *held == nonce {
                *released = true;
                RELEASED.notify_all();
            }
        }
    }
}

/// A Java `OutOfMemoryError` pending while the result is built (one-shot).
pub(crate) fn take_pending_oom() -> bool {
    FAULT
        .compare_exchange(
            FAULT_PENDING_OOM,
            FAULT_NONE,
            Ordering::SeqCst,
            Ordering::SeqCst,
        )
        .is_ok()
}

/// A panic on the secret path whose payload carries [`PANIC_MARKER`] (one-shot).
pub(crate) fn maybe_panic() {
    if FAULT
        .compare_exchange(FAULT_PANIC, FAULT_NONE, Ordering::SeqCst, Ordering::SeqCst)
        .is_ok()
    {
        panic!("{PANIC_MARKER}");
    }
}

/// Holds the secret thread right after seed derivation, while the seed is
/// live, until the memory scanner releases it or the timeout passes.
pub(crate) fn after_seed_derivation(name: &str) {
    if FAULT
        .compare_exchange(
            FAULT_CHECKPOINT,
            FAULT_NONE,
            Ordering::SeqCst,
            Ordering::SeqCst,
        )
        .is_err()
    {
        return;
    }
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| (elapsed.as_nanos() & 0x7fff_ffff_ffff) as i64)
        .unwrap_or(1);
    let Ok(mut checkpoint) = CHECKPOINT.lock() else {
        return;
    };
    *checkpoint = Some((nonce, false));
    log::info!("ZSEED checkpoint {name} {nonce}");
    let (mut checkpoint, _) = RELEASED
        .wait_timeout_while(checkpoint, CHECKPOINT_TIMEOUT, |held| {
            !matches!(held, Some((_, true)))
        })
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let scanned = matches!(*checkpoint, Some((_, true)));
    *checkpoint = None;
    log::info!("ZSEED released {nonce} scanned={scanned}");
}
