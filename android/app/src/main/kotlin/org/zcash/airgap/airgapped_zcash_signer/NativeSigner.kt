package org.zcash.airgap.airgapped_zcash_signer

/** The Rust signer, reached through JNI so the seed never reaches Flutter. */
internal interface NativeSignerApi {
    fun abiVersion(): Int
    fun exportAccount(payload: ByteArray, account: Int): Array<String?>?
    fun signBatch(payload: ByteArray, cbor: ByteArray, digest: ByteArray, account: Int): Array<String?>?
}

/**
 * The natives are bound by `RegisterNatives` in the library's `JNI_OnLoad`, so
 * loading this class fails (with `UnsatisfiedLinkError`) if any of them is
 * missing or mismatched. `proguard-rules.pro` keeps the class and its natives.
 * Each native zeroes the `payload` array right after copying it.
 */
internal object NativeSigner {
    init { System.loadLibrary("signer_core") }

    @JvmStatic external fun abiVersion(): Int
    @JvmStatic external fun exportAccount(payload: ByteArray, account: Int): Array<String?>?
    @JvmStatic external fun signBatch(payload: ByteArray, cbor: ByteArray, digest: ByteArray, account: Int): Array<String?>?
}

internal object ProductionNativeSigner : NativeSignerApi {
    override fun abiVersion() = NativeSigner.abiVersion()
    override fun exportAccount(payload: ByteArray, account: Int) = NativeSigner.exportAccount(payload, account)
    override fun signBatch(payload: ByteArray, cbor: ByteArray, digest: ByteArray, account: Int) =
        NativeSigner.signBatch(payload, cbor, digest, account)
}
