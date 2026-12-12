package org.zcash.airgap.airgapped_zcash_signer

/** Validates native results before they cross the channel into Flutter. */
internal object NativeResults {
    const val MAX_UR_PARTS = 2048
    // Bytewords doubles a 120-byte fragment plus fountain metadata and its checksum.
    private const val MAX_PART_CHARS = 320
    private const val MAX_REQUEST_ID_HEX_CHARS = 2 * 255
    private const val MAX_SIGNATURE_COUNT = 1024
    private val urPart = Regex("^UR:[A-Z0-9-]+/[0-9A-Z/-]+$")
    private val requestId = Regex("^[0-9a-f]+$")
    private val count = Regex("^[0-9]{1,4}$")

    fun parts(raw: Array<String?>?): List<String> {
        if (raw == null || raw.size !in 1..MAX_UR_PARTS) invalid()
        return urParts(raw, start = 0)
    }

    fun signed(raw: Array<String?>?): Map<String, Any> {
        if (raw == null || raw.size !in 3..(MAX_UR_PARTS + 2)) invalid()
        val id = raw[0] ?: invalid()
        if (
            id.length !in 2..MAX_REQUEST_ID_HEX_CHARS ||
                id.length % 2 != 0 ||
                !requestId.matches(id)
        )
            invalid()
        val signatures = raw[1]?.takeIf { count.matches(it) }?.toInt() ?: invalid()
        if (signatures !in 1..MAX_SIGNATURE_COUNT) invalid()
        return mapOf(
            "requestIdHex" to id,
            "signatureCount" to signatures,
            "urParts" to urParts(raw, start = 2),
        )
    }

    fun viewKeys(raw: ByteArray?): ByteArray {
        if (raw?.size == ViewKeyEnvelope.KEYS_BYTES) return raw
        raw?.fill(0)
        invalid()
    }

    private fun urParts(raw: Array<String?>, start: Int): List<String> =
        List(raw.size - start) { index ->
            val part = raw[start + index] ?: invalid()
            if (part.length > MAX_PART_CHARS || !urPart.matches(part)) invalid()
            part
        }

    private fun invalid(): Nothing = throw IllegalStateException(NativeErrors.INTERNAL)
}
