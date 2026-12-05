package org.zcash.airgap.airgapped_zcash_signer

/**
 * Validates native results strictly and fails closed. The limits match what
 * Rust can emit, so a request that passed review is never rejected here.
 */
internal object NativeResults {
    const val MAX_UR_PARTS = 2048
    private val urPart = Regex("^UR:[A-Z0-9-]+/[0-9A-Z/-]+$")
    private val requestId = Regex("^(?:[0-9a-f]{2}){1,255}$")
    private val count = Regex("^[0-9]{1,9}$")

    /** Export: `1..MAX_UR_PARTS` UR parts. */
    fun parts(raw: Array<String?>?): List<String> {
        val parts = raw?.toList() ?: invalid()
        return urParts(parts)
    }

    /** Signing: request id hex, signature count, then `1..MAX_UR_PARTS` UR parts. */
    fun signed(raw: Array<String?>?): Map<String, Any> {
        val items = raw?.toList() ?: invalid()
        if (items.size < 3) invalid()
        val id = items[0]?.takeIf { requestId.matches(it) } ?: invalid()
        val signatures = items[1]?.takeIf { count.matches(it) }?.toInt() ?: invalid()
        return mapOf("requestIdHex" to id, "signatureCount" to signatures, "urParts" to urParts(items.drop(2)))
    }

    /** Viewing keys: exactly [ViewKeyEnvelope.KEYS_BYTES] bytes. */
    fun viewKeys(raw: ByteArray?): ByteArray =
        raw?.takeIf { it.size == ViewKeyEnvelope.KEYS_BYTES } ?: run { raw?.fill(0); invalid() }

    private fun urParts(parts: List<String?>): List<String> {
        if (parts.isEmpty() || parts.size > MAX_UR_PARTS) invalid()
        return parts.map { part -> part?.takeIf { urPart.matches(it) } ?: invalid() }
    }

    private fun invalid(): Nothing = throw IllegalStateException(NativeErrors.INTERNAL)
}
