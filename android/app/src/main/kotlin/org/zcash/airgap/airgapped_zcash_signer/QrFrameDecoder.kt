package org.zcash.airgap.airgapped_zcash_signer

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import java.nio.ByteBuffer

/**
 * Finds and decodes one QR code in a grayscale camera frame (the Y plane of YUV_420_888).
 *
 * ZXing is pure Java, so a crafted QR cannot corrupt memory. A decoder fault on
 * hostile input is treated like an empty frame, never as a crash.
 */
internal class QrFrameDecoder {
    private val reader = MultiFormatReader().apply {
        setHints(mapOf(
            DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
            // Search every row for finder patterns: finds small or distant codes.
            DecodeHintType.TRY_HARDER to true,
            // Also read light-on-dark codes, such as a QR shown in a dark theme.
            DecodeHintType.ALSO_INVERTED to true,
        ))
    }

    /**
     * [luminance] holds [height] rows of [rowStride] bytes, of which the first [width]
     * are pixels. With [centerSquare], only the centred square is searched: the part of
     * the frame the square viewfinder shows. Returns the decoded text, or null if the
     * searched area holds no readable QR.
     */
    fun decode(
        luminance: ByteArray,
        rowStride: Int,
        width: Int,
        height: Int,
        centerSquare: Boolean = false,
    ): String? {
        require(width in 1..rowStride && height > 0 && luminance.size >= rowStride * height)
        val side = minOf(width, height)
        val source = if (centerSquare) {
            PlanarYUVLuminanceSource(luminance, rowStride, height,
                (width - side) / 2, (height - side) / 2, side, side, false)
        } else {
            PlanarYUVLuminanceSource(luminance, rowStride, height, 0, 0, width, height, false)
        }
        return try {
            reader.decodeWithState(BinaryBitmap(HybridBinarizer(source))).text
        } catch (_: ReaderException) {
            null
        } catch (_: RuntimeException) {
            null
        } catch (_: StackOverflowError) {
            null // Deeply nested data on a crafted code must not take the signer down.
        } finally {
            reader.reset()
        }
    }
}

/**
 * Copies a Y plane of [height] rows of [rowStride] bytes into [into], growing it if needed,
 * and returns the array used. The plane's buffer often lacks the last row's padding;
 * those bytes are left as they were and are never read as pixels.
 */
internal fun copyLumaPlane(plane: ByteBuffer, rowStride: Int, height: Int, into: ByteArray): ByteArray {
    val needed = rowStride * height
    val frame = if (into.size < needed) ByteArray(needed) else into
    val pixels = plane.duplicate().apply { rewind() }
    pixels.get(frame, 0, minOf(pixels.remaining(), needed))
    return frame
}
