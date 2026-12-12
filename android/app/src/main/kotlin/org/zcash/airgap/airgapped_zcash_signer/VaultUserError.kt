package org.zcash.airgap.airgapped_zcash_signer

import android.security.keystore.KeyPermanentlyInvalidatedException
import javax.crypto.AEADBadTagException

/**
 * An authored, user-facing vault message. Only these messages are forwarded to Flutter; every other
 * exception is shown as a fixed message (see [VaultMessages.safe]). Subclassing
 * [IllegalArgumentException] keeps callers that treat invalid input as `IllegalArgumentException`
 * working.
 */
internal class VaultUserError(message: String) : IllegalArgumentException(message)

/** Like `require`, but the message is shown to the user. */
internal inline fun userRequire(condition: Boolean, message: () -> String) {
    if (!condition) throw VaultUserError(message())
}

/** Like `check`, but the message is shown to the user. */
internal inline fun userCheck(condition: Boolean, message: () -> String) =
    userRequire(condition, message)

internal object VaultMessages {
    const val GENERIC = "The signer vault is unavailable. No signer data was replaced."

    /**
     * Only authored [VaultUserError] messages reach Flutter; every other exception, including
     * platform exceptions with arbitrary text, maps to a fixed message.
     */
    fun safe(error: Throwable): String =
        when (error) {
            is KeyPermanentlyInvalidatedException ->
                "Android invalidated the encryption key. Restore from your offline backup."
            is AEADBadTagException ->
                "Signer data failed its integrity check. Restore from your offline backup."
            is VaultUserError -> error.message ?: GENERIC
            else -> GENERIC
        }
}
