package org.zcash.airgap.airgapped_zcash_signer

/**
 * The encrypted viewing-key file: exactly 166 bytes, a 4-byte header, the 12-byte GCM IV and 150
 * bytes of ciphertext (134 bytes of keys plus the tag). Its third header byte and its AAD differ
 * from the seed vault's, so neither parser accepts the other file. The plaintext is built and
 * parsed only in Rust; Kotlin treats it as opaque bytes.
 */
internal object ViewKeyEnvelope {
    val aad: ByteArray
        get() = "org.zcash.zigner/view-keys/v1".toByteArray(Charsets.US_ASCII)

    private val header = byteArrayOf(0x5a, 0x47, 0x56, 0x01)
    const val KEYS_BYTES = 134
    const val CIPHERTEXT_BYTES = KEYS_BYTES + 16
    const val FILE_BYTES = 4 + 12 + CIPHERTEXT_BYTES

    fun encode(iv: ByteArray, ciphertext: ByteArray): ByteArray {
        require(iv.size == 12 && ciphertext.size == CIPHERTEXT_BYTES)
        return header + iv + ciphertext
    }

    /** The IV and ciphertext, or null if [bytes] is not a viewing-key file. */
    fun decode(bytes: ByteArray): Pair<ByteArray, ByteArray>? {
        if (bytes.size != FILE_BYTES || !bytes.copyOfRange(0, 4).contentEquals(header)) return null
        return bytes.copyOfRange(4, 16) to bytes.copyOfRange(16, FILE_BYTES)
    }
}
