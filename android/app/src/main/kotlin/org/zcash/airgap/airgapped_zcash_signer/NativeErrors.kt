package org.zcash.airgap.airgapped_zcash_signer

/**
 * Maps native failures to fixed messages. Rust reports a failure only as an
 * `IllegalStateException` whose message is one code from a closed set;
 * anything else (including JVM errors) maps to the generic message.
 */
internal object NativeErrors {
    const val PAYLOAD = "E_PAYLOAD"
    const val POLICY = "E_POLICY"
    const val DIGEST = "E_DIGEST"
    const val ACCOUNT = "E_ACCOUNT"
    const val INTERRUPTED = "E_INTERRUPTED"
    const val INTERNAL = "E_INTERNAL"
    private val codes = setOf(PAYLOAD, POLICY, DIGEST, ACCOUNT, INTERRUPTED, INTERNAL)

    const val NOT_READY = "Zigner's signing component could not start. Reinstall the app."

    fun code(error: Throwable): String =
        if (error is IllegalStateException && error.message in codes) error.message!! else INTERNAL

    fun message(code: String): String = when (code) {
        PAYLOAD -> "Your stored signer could not be read. Restore from your offline backup."
        POLICY -> "This request failed Zigner's safety checks. Nothing was signed."
        DIGEST -> "This request does not match the one you reviewed. Nothing was signed."
        ACCOUNT -> "This account is not available in Zigner."
        INTERRUPTED -> OperationGate.INTERRUPTED_MESSAGE
        else -> "Zigner could not finish. Nothing was signed or exported."
    }
}
