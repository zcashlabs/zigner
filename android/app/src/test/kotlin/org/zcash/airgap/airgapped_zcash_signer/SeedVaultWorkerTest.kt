package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.*
import org.junit.Test

/** Drives the real export/sign worker with a counting cipher and a fake native entry point. */
class SeedVaultWorkerTest {
    private var now = 0L
    private var decrypts = 0
    private var natives = 0
    private val plaintexts = mutableListOf<ByteArray>()

    private fun op(method: String = "signBatch") =
        Operation(
            method,
            1,
            object : Reply {
                override fun success(value: Any?) {}

                override fun error(code: String, message: String) {}

                override fun notImplemented() {}
            },
            deadline = 100,
        )

    private fun worker(
        afterDecrypt: () -> Unit = {},
        native: NativeSignerApi = CountingNative { natives++ },
    ) =
        SeedWorker(
            decrypt = { _, ciphertext ->
                decrypts++
                ciphertext.copyOf().also {
                    plaintexts += it
                    afterDecrypt()
                }
            },
            native = native,
            clock = { now },
            failureMessage = { error ->
                if (error is IllegalStateException && error.message?.startsWith("E_") == true)
                    NativeErrors.message(NativeErrors.code(error))
                else VaultMessages.safe(error)
            },
        )

    private val request = SeedJob.Sign(SignRequest(byteArrayOf(1), ByteArray(32), ByteArray(32)))

    @Test
    fun notAdmissibleBeforeDecryptMeansNoDecrypt() {
        val op = op().also { it.valid.set(false) }
        assertSame(Outcome.Interrupted, worker().run(op, "c", byteArrayOf(9), request))
        assertEquals(0, decrypts)
        assertEquals(0, natives)
    }

    @Test
    fun notAdmissibleAfterDecryptMeansNoNativeCallAndAWipedPlaintext() {
        val op = op()
        val outcome =
            worker(afterDecrypt = { op.valid.set(false) }).run(op, "c", byteArrayOf(9, 9), request)
        assertSame(Outcome.Interrupted, outcome)
        assertEquals(1, decrypts)
        assertEquals(0, natives)
        assertTrue(plaintexts.single().all { it == 0.toByte() })
    }

    @Test
    fun successReturnsValidatedResultsAndWipesThePlaintext() {
        val signed = worker().run(op(), "c", byteArrayOf(9), request) as Outcome.Success
        assertEquals(
            mapOf("requestIdHex" to "ab", "signatureCount" to 1, "urParts" to listOf("UR:X/1")),
            signed.value,
        )
        val exported =
            worker().run(op("exportAccount"), "c", byteArrayOf(9), SeedJob.Export)
                as Outcome.Success
        assertEquals(listOf("UR:X/1"), exported.value)
        assertTrue(plaintexts.all { p -> p.all { it == 0.toByte() } })
    }

    @Test
    fun nativeErrorsBecomeFixedMessages() {
        for ((thrown, expected) in
            listOf(
                IllegalStateException("E_DIGEST") to NativeErrors.message(NativeErrors.DIGEST),
                IllegalStateException("internal detail") to VaultMessages.GENERIC,
                UnsatisfiedLinkError("dlopen failed: secret path") to VaultMessages.GENERIC,
            )) {
            val native =
                object : NativeSignerApi by CountingNative({}) {
                    override fun signBatch(
                        payload: ByteArray,
                        cbor: ByteArray,
                        digest: ByteArray,
                        reviewDigest: ByteArray,
                        account: Int,
                    ): Array<String?> = throw thrown
                }
            val outcome =
                worker(native = native).run(op(), "c", byteArrayOf(9), request) as Outcome.Failure
            assertEquals("VAULT_ERROR", outcome.code)
            assertEquals(expected, outcome.message)
        }
    }

    @Test
    fun deriveViewKeysKeepsTheKeysAndRepliesOnlyTrue() {
        var kept: ByteArray? = null
        val outcome =
            worker()
                .run(
                    op("prepareViewKeys"),
                    "c",
                    byteArrayOf(9),
                    SeedJob.DeriveViewKeys { kept = it },
                ) as Outcome.Success
        assertEquals(true, outcome.value)
        assertEquals(ViewKeyEnvelope.KEYS_BYTES, kept!!.size)
        assertTrue(plaintexts.single().all { it == 0.toByte() })
    }

    @Test
    fun deriveViewKeysWithAWrongLengthFails() {
        val native =
            object : NativeSignerApi by CountingNative({}) {
                override fun deriveViewKeys(payload: ByteArray, account: Int) = ByteArray(10)
            }
        var kept: ByteArray? = null
        val outcome =
            worker(native = native)
                .run(
                    op("prepareViewKeys"),
                    "c",
                    byteArrayOf(9),
                    SeedJob.DeriveViewKeys { kept = it },
                )
        assertTrue(outcome is Outcome.Failure)
        assertNull(kept)
    }

    @Test
    fun prepareViewKeysNotAdmissibleBeforeDecryptMeansNoDecrypt() {
        val op = op("prepareViewKeys").also { it.valid.set(false) }
        assertSame(
            Outcome.Interrupted,
            worker().run(op, "c", byteArrayOf(9), SeedJob.DeriveViewKeys {}),
        )
        assertEquals(0, decrypts)
    }

    @Test
    fun aNativeErrorAfterInvalidationIsReportedAsInterrupted() {
        val gate = OperationGate({ now }, { _, _ -> }, { _, _ -> }, { _, _ -> })
        val replies = mutableListOf<String>()
        val op =
            gate.reserve(
                "signBatch",
                1,
                object : Reply {
                    override fun success(value: Any?) {
                        replies += "success"
                    }

                    override fun error(code: String, message: String) {
                        replies += code
                    }

                    override fun notImplemented() {}
                },
            )!!
        gate.beginPrompt(op) {}
        gate.authenticationSucceeded(op, "c", false)
        val native =
            object : NativeSignerApi by CountingNative({}) {
                override fun signBatch(
                    payload: ByteArray,
                    cbor: ByteArray,
                    digest: ByteArray,
                    reviewDigest: ByteArray,
                    account: Int,
                ): Array<String?> {
                    gate.background() // The stop arrives while native work runs.
                    throw IllegalStateException("E_INTERNAL")
                }
            }
        val outcome = worker(native = native).run(op, "c", byteArrayOf(9), request)
        assertTrue(outcome is Outcome.Failure)
        gate.complete(op, outcome)
        assertEquals(listOf("VAULT_INTERRUPTED"), replies)
    }
}
