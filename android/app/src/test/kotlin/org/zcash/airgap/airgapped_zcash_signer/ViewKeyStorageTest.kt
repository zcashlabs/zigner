package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.*
import org.junit.Test

class ViewKeyStorageTest {
    private val iv = ByteArray(12) { 1 }
    private val ciphertext = ByteArray(ViewKeyEnvelope.CIPHERTEXT_BYTES) { 2 }

    @Test
    fun envelopeIsExactly166Bytes() {
        val file = ViewKeyEnvelope.encode(iv, ciphertext)
        assertEquals(166, file.size)
        val (decodedIv, decoded) = ViewKeyEnvelope.decode(file)!!
        assertArrayEquals(iv, decodedIv)
        assertArrayEquals(ciphertext, decoded)
        assertNull(ViewKeyEnvelope.decode(file + 0))
        assertNull(ViewKeyEnvelope.decode(file.copyOf(165)))
        assertThrows(IllegalArgumentException::class.java) {
            ViewKeyEnvelope.encode(iv, ciphertext + 0)
        }
        assertThrows(IllegalArgumentException::class.java) {
            ViewKeyEnvelope.encode(iv.copyOf(11), ciphertext)
        }
    }

    @Test
    fun neitherParserAcceptsTheOtherFile() {
        val vaultShaped = VaultEnvelope.encode(iv, ciphertext)
        assertEquals(166, vaultShaped.size)
        assertNull(ViewKeyEnvelope.decode(vaultShaped))
        assertThrows(VaultUserError::class.java) {
            VaultEnvelope.decode(ViewKeyEnvelope.encode(iv, ciphertext))
        }
        assertFalse(VaultEnvelope.aad.contentEquals(ViewKeyEnvelope.aad))
    }

    private fun precheck(
        exists: Boolean = true,
        bytes: ByteArray = ViewKeyEnvelope.encode(iv, ciphertext),
        length: Long = bytes.size.toLong(),
        key: () -> String? = { "key" },
        reads: MutableList<String> = mutableListOf(),
    ) =
        ViewKeyPrecheck.run(
            exists = { exists },
            length = { length },
            readFully = {
                reads += "read"
                bytes
            },
            verifiedKey = {
                reads += "key"
                key()
            },
        )

    @Test
    fun readyMissingAndEachDamagedCause() {
        val ready = precheck() as ViewKeyPrecheck.State.Ready
        assertEquals("key", ready.key)
        assertArrayEquals(iv, ready.iv)
        assertSame(ViewKeyPrecheck.State.Missing, precheck(exists = false))
        assertSame(ViewKeyPrecheck.State.Damaged, precheck(length = 2064))
        assertSame(
            ViewKeyPrecheck.State.Damaged,
            precheck(bytes = VaultEnvelope.encode(iv, ciphertext)),
        )
        assertSame(ViewKeyPrecheck.State.Damaged, precheck(key = { null }))
        assertSame(
            ViewKeyPrecheck.State.Unavailable,
            precheck(key = { throw VaultUserError("no key") }),
        )
        assertSame(
            ViewKeyPrecheck.State.Unavailable,
            ViewKeyPrecheck.run<String>(
                { true },
                { 166 },
                { throw java.io.IOException("read") },
                { "key" },
            ),
        )
    }

    @Test
    fun aWrongLengthIsRejectedBeforeReadingOrTouchingTheKey() {
        val reads = mutableListOf<String>()
        assertSame(ViewKeyPrecheck.State.Damaged, precheck(length = 10_000_000, reads = reads))
        assertTrue(reads.isEmpty())
        val missing = mutableListOf<String>()
        assertSame(ViewKeyPrecheck.State.Missing, precheck(exists = false, reads = missing))
        assertTrue(missing.isEmpty())
    }

    @Test
    fun eraseRunsEveryStepInOrderAndFailsOnlyForRequiredOnes() {
        val ran = mutableListOf<Int>()
        fun step(index: Int, fails: Boolean): () -> Unit = {
            ran += index
            if (fails) error("step $index")
        }
        var pending = true
        val finish = { pending = false }
        assertThrows(VaultUserError::class.java) {
            EraseSteps.run(step(1, true), step(2, true), step(3, false), finish = finish)
        }
        assertEquals(listOf(1, 2, 3), ran)
        assertTrue(pending)
        ran.clear()
        EraseSteps.run(step(1, false), step(2, false), step(3, false), finish = finish)
        assertEquals(listOf(1, 2, 3), ran)
        assertFalse(pending)
    }

    @Test
    fun newNativeCodesHaveFixedMessages() {
        assertEquals(NativeErrors.REVIEW, NativeErrors.code(IllegalStateException("E_REVIEW")))
        assertEquals(NativeErrors.VIEWKEYS, NativeErrors.code(IllegalStateException("E_VIEWKEYS")))
        assertEquals(NativeErrors.REVIEW_MESSAGE, NativeErrors.message(NativeErrors.REVIEW))
        assertTrue(NativeErrors.message(NativeErrors.VIEWKEYS).contains("Change detection"))
    }

    @Test
    fun changeDetectionMethodsAreGatedLikeSeedOperations() {
        assertTrue("prepareViewKeys" in OperationGate.EXPORT_SIGN)
        assertTrue("prepareViewKeys" in OperationGate.AUTHENTICATED)
        assertTrue("sealViewKeys" in OperationGate.AUTHENTICATED)
        assertFalse("sealViewKeys" in OperationGate.EXPORT_SIGN)
        assertFalse("sealViewKeys" in VaultCipher.DECRYPTING)
        assertFalse("unlock" in VaultCipher.DECRYPTING)
    }

    @Test
    fun viewKeyResultsMustHaveTheExactLength() {
        assertEquals(134, NativeResults.viewKeys(ByteArray(134)).size)
        val short = ByteArray(10) { 5 }
        assertThrows(IllegalStateException::class.java) { NativeResults.viewKeys(short) }
        assertTrue(short.all { it == 0.toByte() })
        assertThrows(IllegalStateException::class.java) { NativeResults.viewKeys(null) }
    }
}
