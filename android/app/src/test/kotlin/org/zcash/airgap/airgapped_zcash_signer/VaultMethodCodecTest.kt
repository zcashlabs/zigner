package org.zcash.airgap.airgapped_zcash_signer

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodCodec
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

class VaultMethodCodecTest {
    private object Unencodable

    /** Counts encodings and refuses [Unencodable]. */
    private class CountingCodec(private val failErrors: Boolean = false) :
        MethodCodec by StandardMethodCodec.INSTANCE {
        var successEncodings = 0

        override fun encodeSuccessEnvelope(result: Any?): ByteBuffer {
            successEncodings++
            if (result === Unencodable || (result is List<*> && Unencodable in result))
                throw IllegalArgumentException("Unsupported value")
            return StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(result)
        }

        override fun encodeErrorEnvelope(
            errorCode: String,
            errorMessage: String?,
            errorDetails: Any?,
        ): ByteBuffer {
            if (failErrors) throw OutOfMemoryError("synthetic")
            return StandardMethodCodec.INSTANCE.encodeErrorEnvelope(
                errorCode,
                errorMessage,
                errorDetails,
            )
        }
    }

    /** A messenger that delivers one incoming call and records every reply submitted. */
    private class FakeMessenger : BinaryMessenger {
        var handler: BinaryMessenger.BinaryMessageHandler? = null
        val submitted = mutableListOf<ByteBuffer?>()

        override fun send(channel: String, message: ByteBuffer?) {}

        override fun send(
            channel: String,
            message: ByteBuffer?,
            callback: BinaryMessenger.BinaryReply?,
        ) {}

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
        ) {
            this.handler = handler
        }

        fun call(method: String) {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, null))
            message.rewind()
            handler!!.onMessage(message) { reply -> submitted += reply }
        }
    }

    private fun channel(codec: CountingCodec): Pair<FakeMessenger, () -> MethodChannel.Result> {
        val messenger = FakeMessenger()
        var result: MethodChannel.Result? = null
        MethodChannel(messenger, "vault", VaultMethodCodec(codec)).setMethodCallHandler { _, r ->
            result = r
        }
        messenger.call("exportAccount")
        return messenger to { result!! }
    }

    private fun decode(reply: ByteBuffer?): Any? {
        reply!!.rewind()
        return StandardMethodCodec.INSTANCE.decodeEnvelope(reply)
    }

    @Test
    fun anExportReplyThatCannotBeEncodedBecomesOneFixedError() {
        val codec = CountingCodec()
        val (messenger, result) = channel(codec)
        result().success(ExportSignReply(listOf("UR:A", Unencodable)))
        assertEquals(1, codec.successEncodings)
        assertEquals(1, messenger.submitted.size)
        try {
            decode(messenger.submitted.single())
            fail()
        } catch (e: io.flutter.plugin.common.FlutterException) {
            assertEquals("VAULT_ERROR", e.code)
            assertEquals(NativeErrors.message(NativeErrors.INTERNAL), e.message)
        }
    }

    @Test
    fun aNormalExportReplyIsEncodedOnceAndSubmittedOnce() {
        val codec = CountingCodec()
        val (messenger, result) = channel(codec)
        result().success(ExportSignReply(listOf("UR:A")))
        assertEquals(1, codec.successEncodings)
        assertEquals(listOf("UR:A"), decode(messenger.submitted.single()))
    }

    @Test
    fun anUnencodableFixedErrorSubmitsNothing() {
        val codec = CountingCodec(failErrors = true)
        val (messenger, result) = channel(codec)
        try {
            result().success(ExportSignReply(Unencodable))
            fail()
        } catch (_: OutOfMemoryError) {}
        assertEquals(1, codec.successEncodings)
        assertTrue(messenger.submitted.isEmpty())
    }

    @Test
    fun otherRepliesAreNeverConvertedToVaultErrors() {
        val codec = CountingCodec()
        val (messenger, result) = channel(codec)
        // For example a committed erase whose reply cannot be encoded.
        try {
            result().success(Unencodable)
            fail()
        } catch (_: IllegalArgumentException) {}
        assertTrue(messenger.submitted.isEmpty())
        val (other, second) = channel(CountingCodec())
        second().success(null)
        assertNull(decode(other.submitted.single()))
    }
}
