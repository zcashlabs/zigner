package org.zcash.airgap.airgapped_zcash_signer

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import kotlin.random.Random

class QrFrameDecoderTest {
    // A UR fountain part as large as Vizor sends: uppercase alphanumeric, about 300 characters.
    private val part = "UR:ZCASH-SIGN-BATCH/12-9/" + "LPBTAHSBCXFHLRSGRSTPDPRFMOQZAZOLFZLSOHHGOYLKBYRHLAPRSOLASGRS".repeat(5)

    /** Renders [text] as a camera-like Y plane: [quiet] padding, row stride wider than the image. */
    private fun frame(text: String, size: Int, stride: Int, dark: Int, light: Int): ByteArray {
        val matrix = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, size, size,
            mapOf(EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.L))
        val bytes = ByteArray(stride * size) { 0x55 }
        for (y in 0 until size) for (x in 0 until size) {
            bytes[y * stride + x] = (if (matrix[x, y]) dark else light).toByte()
        }
        return bytes
    }

    @Test fun readsAnAnimatedUrPartWithPaddedRows() {
        assertEquals(part, QrFrameDecoder().decode(frame(part, 480, 512, 20, 235), 512, 480, 480))
    }

    @Test fun readsLowContrastFrames() {
        // A dim screen in a bright room: about 40 grey levels between modules.
        assertEquals(part, QrFrameDecoder().decode(frame(part, 480, 480, 100, 140), 480, 480, 480))
    }

    @Test fun readsLightOnDarkCodes() {
        assertEquals(part, QrFrameDecoder().decode(frame(part, 480, 480, 235, 20), 480, 480, 480))
    }

    @Test fun reusesOneDecoderAcrossFrames() {
        val decoder = QrFrameDecoder()
        val noise = ByteArray(320 * 240).also { Random(7).nextBytes(it) }
        assertNull(decoder.decode(noise, 320, 320, 240))
        assertEquals("UR:BYTES/HDCXLKAHSSQZWFVSLOFZOE", decoder.decode(
            frame("UR:BYTES/HDCXLKAHSSQZWFVSLOFZOE", 240, 240, 0, 255), 240, 240, 240))
    }

    @Test fun treatsBlankAndNoisyFramesAsEmpty() {
        val decoder = QrFrameDecoder()
        assertNull(decoder.decode(ByteArray(640 * 480), 640, 640, 480))
        assertNull(decoder.decode(ByteArray(640 * 480) { -1 }, 640, 640, 480))
        repeat(20) { seed ->
            val noise = ByteArray(640 * 480).also { Random(seed).nextBytes(it) }
            assertNull(decoder.decode(noise, 640, 640, 480))
        }
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsABufferSmallerThanTheFrame() {
        QrFrameDecoder().decode(ByteArray(100), 640, 640, 480)
    }
}
