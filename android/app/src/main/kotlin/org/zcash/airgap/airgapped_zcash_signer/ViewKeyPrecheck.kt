package org.zcash.airgap.airgapped_zcash_signer

/**
 * Whether change detection can be used, decided without any prompt. Unlike [VaultPrecheck], it
 * never throws and never creates a key: a missing or damaged viewing-key file only turns change
 * detection off.
 */
internal object ViewKeyPrecheck {
    sealed class State<out K> {
        class Ready<K>(val key: K, val iv: ByteArray, val ciphertext: ByteArray) : State<K>()

        /** No viewing-key file. */
        object Missing : State<Nothing>()

        /** A file exists but can never be used: wrong size or header, or no key. */
        object Damaged : State<Nothing>()

        /**
         * The check itself failed (I/O or Keystore). The file is kept and this unlock goes without
         * change detection; the next one tries again.
         */
        object Unavailable : State<Nothing>()
    }

    fun <K> run(
        exists: () -> Boolean,
        length: () -> Long,
        readFully: () -> ByteArray,
        /** The existing, hardware-verified key, or null. May throw. */
        verifiedKey: () -> K?,
    ): State<K> =
        try {
            when {
                !exists() -> State.Missing
                // Bound the read before allocating.
                length() != ViewKeyEnvelope.FILE_BYTES.toLong() -> State.Damaged
                else -> {
                    val decoded = ViewKeyEnvelope.decode(readFully())
                    val key = decoded?.let { verifiedKey() }
                    if (decoded == null || key == null) State.Damaged
                    else State.Ready(key, decoded.first, decoded.second)
                }
            }
        } catch (_: Exception) {
            State.Unavailable
        }
}
