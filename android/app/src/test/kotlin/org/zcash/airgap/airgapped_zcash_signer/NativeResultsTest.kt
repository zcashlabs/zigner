package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.*
import org.junit.Test

class NativeResultsTest {
    private fun rejected(block: () -> Unit) {
        try {
            block()
            fail("accepted")
        } catch (e: IllegalStateException) {
            assertEquals(NativeErrors.INTERNAL, e.message)
        }
    }

    @Test
    fun exportPartsAreStrict() {
        assertEquals(
            listOf("UR:ZCASH-ACCOUNTS/1-3/LPADAX"),
            NativeResults.parts(arrayOf("UR:ZCASH-ACCOUNTS/1-3/LPADAX")),
        )
        assertEquals(
            NativeResults.MAX_UR_PARTS,
            NativeResults.parts(Array(NativeResults.MAX_UR_PARTS) { "UR:A/B" }).size,
        )
        rejected { NativeResults.parts(arrayOf("UR:A/" + "B".repeat(320))) }
        rejected { NativeResults.parts(Array(NativeResults.MAX_UR_PARTS + 1) { "UR:A/B" }) }
        for (bad in
            listOf(
                null,
                emptyArray(),
                arrayOf<String?>(null),
                arrayOf<String?>(""),
                arrayOf<String?>("ur:a/b"),
                arrayOf<String?>("UR:A/b"),
                arrayOf<String?>("UR:A/B\n"),
            )) {
            rejected { NativeResults.parts(bad) }
        }
    }

    @Test
    fun signedResultsAreStrict() {
        val id = "ab".repeat(255)
        assertEquals(
            mapOf("requestIdHex" to id, "signatureCount" to 2, "urParts" to listOf("UR:A/B")),
            NativeResults.signed(arrayOf(id, "2", "UR:A/B")),
        )
        for (bad in
            listOf(
                arrayOf<String?>(id, "2"),
                arrayOf<String?>("ab".repeat(256), "2", "UR:A/B"),
                arrayOf<String?>("abc", "2", "UR:A/B"),
                arrayOf<String?>("AB", "2", "UR:A/B"),
                arrayOf<String?>("", "2", "UR:A/B"),
                arrayOf<String?>("ab", "-1", "UR:A/B"),
                arrayOf<String?>("ab", "x", "UR:A/B"),
                arrayOf<String?>("ab", "2", "nope"),
                arrayOf<String?>("ab", null, "UR:A/B"),
            )) rejected { NativeResults.signed(bad) }
    }
}
