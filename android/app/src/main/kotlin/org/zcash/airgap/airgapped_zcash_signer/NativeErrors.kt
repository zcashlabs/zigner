package org.zcash.airgap.airgapped_zcash_signer

/**
 * Maps native failures to fixed messages. Rust reports a failure only as an `IllegalStateException`
 * whose message is one code from a closed set; anything else (including JVM errors) maps to the
 * generic message.
 */
internal object NativeErrors {
    const val PAYLOAD = "E_PAYLOAD"
    const val POLICY = "E_POLICY"
    const val DIGEST = "E_DIGEST"
    const val ACCOUNT = "E_ACCOUNT"
    const val REVIEW = "E_REVIEW"
    const val VIEWKEYS = "E_VIEWKEYS"
    const val INTERRUPTED = "E_INTERRUPTED"
    const val INTERNAL = "E_INTERNAL"
    private val codes =
        setOf(PAYLOAD, POLICY, DIGEST, ACCOUNT, REVIEW, VIEWKEYS, INTERRUPTED, INTERNAL)

    // Dart matches this text exactly (seed_vault.dart `reviewLabelsRefused`); keep it on one line.
    const val REVIEW_MESSAGE =
        "Your signer could not confirm the change labels you reviewed. Nothing was signed. Change detection has been turned off until you turn it on again from a review."

    const val NOT_READY = "Zigner's signing component could not start. Reinstall the app."

    fun code(error: Throwable): String =
        if (error is IllegalStateException && error.message in codes) error.message!! else INTERNAL

    fun message(code: String): String =
        when (code) {
            PAYLOAD -> "Your stored signer could not be read. Restore from your offline backup."
            POLICY -> "This request failed Zigner's safety checks. Nothing was signed."
            DIGEST -> "This request does not match the one you reviewed. Nothing was signed."
            ACCOUNT -> "This account is not available in Zigner."
            REVIEW -> REVIEW_MESSAGE
            VIEWKEYS -> "Change detection data could not be read and was removed. Unlock again."
            INTERRUPTED -> OperationGate.INTERRUPTED_MESSAGE
            else -> "Zigner could not finish. Nothing was signed or exported."
        }
}
