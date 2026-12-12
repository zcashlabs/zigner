// The seed and signing paths are reached only through the Android JNI entry
// points (`native_signer`), so host builds see them as unused outside tests.
#![cfg_attr(not(target_os = "android"), allow(dead_code))]

mod alloc;
pub mod api;
mod bip39_seed;
mod error_code;
mod frb_generated;
#[cfg(target_os = "android")]
mod native_signer;
mod runtime_init;
mod secure_thread;
#[cfg(zigner_selftest)]
mod selftest;
#[cfg(test)]
mod test_fixtures;
mod ur_scan;
mod view_keys;

// Self-test hooks must never reach an optimized (shipped) library. Gradle also
// refuses to build any non-self-test variant with these cfgs.
#[cfg(all(
    any(zigner_selftest, zigner_selftest_bad_registration),
    not(debug_assertions)
))]
compile_error!("Zigner self-test hooks are only allowed in debug builds.");

// Every freed heap block is wiped (see `alloc`).
#[global_allocator]
static GLOBAL: alloc::ZeroizeOnFree<std::alloc::System> = alloc::ZeroizeOnFree(std::alloc::System);
