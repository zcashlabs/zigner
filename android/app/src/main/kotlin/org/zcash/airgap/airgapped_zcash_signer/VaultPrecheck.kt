package org.zcash.airgap.airgapped_zcash_signer

/**
 * The checks every vault operation passes before any prompt, in this order:
 * the vault exists, the device is secure, the key is present and hardware
 * protected, and the stored envelope is within bounds with a supported header.
 */
internal object VaultPrecheck {
    const val MAX_VAULT_BYTES = 2064L

    class Checked<K>(val key: K, val iv: ByteArray, val ciphertext: ByteArray)

    fun <K> run(
        exists: () -> Boolean,
        requireDeviceLock: () -> Unit,
        verifiedKey: () -> K,
        length: () -> Long,
        readFully: () -> ByteArray,
    ): Checked<K> {
        userRequire(exists()) { "No signer is stored on this device." }
        requireDeviceLock()
        val key = verifiedKey()
        // Bound reads before allocating, including corrupt or hostile local files.
        userRequire(length() <= MAX_VAULT_BYTES) { "Signer vault is damaged." }
        val (iv, ciphertext) = VaultEnvelope.decode(readFully())
        return Checked(key, iv, ciphertext)
    }
}
