package org.zcash.airgap.airgapped_zcash_signer

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer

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
     * are pixels. Returns the decoded text, or null if the frame holds no readable QR.
     */
    fun decode(luminance: ByteArray, rowStride: Int, width: Int, height: Int): String? {
        require(width in 1..rowStride && height > 0 && luminance.size >= rowStride * height)
        val source = PlanarYUVLuminanceSource(luminance, rowStride, height, 0, 0, width, height, false)
        return try {
            reader.decodeWithState(BinaryBitmap(HybridBinarizer(source))).text
        } catch (_: ReaderException) {
            null
        } catch (_: RuntimeException) {
            null
        } finally {
            reader.reset()
        }
    }
}
