package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.*
import org.junit.Test

class VaultPrecheckTest {
    private val valid = byteArrayOf(0x5a, 0x47, 0x4e, 0x01) + ByteArray(12) + ByteArray(33)

    @Test
    fun damagedVaultFilesAreRejectedBeforeAnyPromptOrCipherInit() {
        val wrongVersion = valid.copyOf().also { it[3] = 2 }
        for ((length, bytes) in
            listOf(
                48L to valid.copyOf(48),
                2065L to ByteArray(2065),
                valid.size.toLong() to wrongVersion,
            )) {
            val steps = mutableListOf<String>()
            try {
                VaultPrecheck.run(
                    { true },
                    { steps += "lock" },
                    {
                        steps += "key"
                        "key"
                    },
                    { length },
                    {
                        steps += "read"
                        bytes
                    },
                )
                steps += "cipher init"
                fail("accepted")
            } catch (e: VaultUserError) {
                assertTrue(e.message!!.contains("damaged"))
            }
            assertFalse(steps.contains("cipher init"))
            assertEquals(listOf("lock", "key"), steps.take(2))
        }
    }

    @Test
    fun checksRunInOrder() {
        val steps = mutableListOf<String>()
        try {
            VaultPrecheck.run(
                { false },
                { steps += "lock" },
                { steps += "key" },
                { 0 },
                { ByteArray(0) },
            )
            fail()
        } catch (e: VaultUserError) {
            assertEquals("No signer is stored on this device.", e.message)
        }
        assertTrue(steps.isEmpty())
        val checked =
            VaultPrecheck.run(
                { true },
                { steps += "lock" },
                {
                    steps += "key"
                    "k"
                },
                {
                    steps += "length"
                    valid.size.toLong()
                },
                {
                    steps += "read"
                    valid
                },
            )
        assertEquals(listOf("lock", "key", "length", "read"), steps)
        assertEquals("k", checked.key)
        assertEquals(12, checked.iv.size)
        assertEquals(33, checked.ciphertext.size)
    }

    @Test
    fun boundedReadRejectsAnOversizedStreamAfterOneExtraByte() {
        val source = java.io.ByteArrayInputStream(ByteArray(4096))
        assertThrows(IllegalArgumentException::class.java) { readBounded(source, 2048) }
        assertEquals(4096 - 2049, source.available())
        assertArrayEquals(byteArrayOf(1, 2), readBounded(byteArrayOf(1, 2).inputStream(), 2))
    }
}
