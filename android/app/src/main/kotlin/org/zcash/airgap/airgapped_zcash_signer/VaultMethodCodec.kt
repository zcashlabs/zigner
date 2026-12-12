package org.zcash.airgap.airgapped_zcash_signer

import io.flutter.plugin.common.MethodCodec
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer

/** Marks an export or signing success, the only replies this codec treats specially. */
internal class ExportSignReply(val value: Any)

/**
 * The vault channel's codec: identical to [StandardMethodCodec] on the wire. An [ExportSignReply]
 * is encoded once; if that fails, nothing has been sent and a small fixed error is encoded instead.
 * Every other value is encoded exactly as [StandardMethodCodec] does, so a committed `save` or
 * `erase` is never reported as a vault error by the codec.
 */
internal class VaultMethodCodec(private val delegate: MethodCodec = StandardMethodCodec.INSTANCE) :
    MethodCodec by delegate {
    override fun encodeSuccessEnvelope(result: Any?): ByteBuffer {
        if (result !is ExportSignReply) return delegate.encodeSuccessEnvelope(result)
        val encoded =
            try {
                delegate.encodeSuccessEnvelope(result.value)
            } catch (_: Throwable) {
                null
            }
        // If even the fixed error cannot be encoded, this throws to the caller.
        return encoded
            ?: delegate.encodeErrorEnvelope(
                "VAULT_ERROR",
                NativeErrors.message(NativeErrors.INTERNAL),
                null,
            )
    }
}
