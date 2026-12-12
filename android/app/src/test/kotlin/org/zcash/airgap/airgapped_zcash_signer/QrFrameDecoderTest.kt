package org.zcash.airgap.airgapped_zcash_signer

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import java.nio.ByteBuffer
import kotlin.random.Random
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class QrFrameDecoderTest {
    // A UR fountain part as large as Vizor sends: uppercase alphanumeric, about 300 characters.
    private val part =
        "UR:ZCASH-SIGN-BATCH/12-9/" +
            "LPBTAHSBCXFHLRSGRSTPDPRFMOQZAZOLFZLSOHHGOYLKBYRHLAPRSOLASGRS".repeat(5)

    /** Pixel (x, y) of a QR for [text], [size] pixels square: true where the module is dark. */
    private fun qr(text: String, size: Int): (Int, Int) -> Boolean {
        val matrix =
            QRCodeWriter()
                .encode(
                    text,
                    BarcodeFormat.QR_CODE,
                    size,
                    size,
                    mapOf(EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.L),
                )
        return { x, y -> matrix[x, y] }
    }

    /**
     * A camera-like Y plane: [width]x[height] pixels in rows of [stride] bytes, background [light],
     * with a [size]-pixel QR at ([left], [top]) whose pixel (x, y) is [pixel].
     */
    private fun frame(
        text: String,
        size: Int,
        stride: Int,
        dark: Int,
        light: Int,
        width: Int = size,
        height: Int = size,
        left: Int = 0,
        top: Int = 0,
        pixel: (Int, Int) -> Pair<Int, Int> = { x, y -> x to y },
    ): ByteArray {
        val dot = qr(text, size)
        val bytes = ByteArray(stride * height) { 0x55 }
        for (y in 0 until height) for (x in 0 until width) bytes[y * stride + x] = light.toByte()
        for (y in 0 until size) for (x in 0 until size) {
            val (qx, qy) = pixel(x, y)
            bytes[(top + y) * stride + left + x] = (if (dot(qx, qy)) dark else light).toByte()
        }
        return bytes
    }

    @Test
    fun readsAnAnimatedUrPartWithPaddedRows() {
        assertEquals(part, QrFrameDecoder().decode(frame(part, 480, 512, 20, 235), 512, 480, 480))
    }

    @Test
    fun readsLowContrastFrames() {
        // A dim screen in a bright room: about 40 grey levels between modules.
        assertEquals(part, QrFrameDecoder().decode(frame(part, 480, 480, 100, 140), 480, 480, 480))
    }

    @Test
    fun readsLightOnDarkCodes() {
        assertEquals(part, QrFrameDecoder().decode(frame(part, 480, 480, 235, 20), 480, 480, 480))
    }

    @Test
    fun readsACodeTurnedOnItsSide() {
        // The camera sensor is mounted sideways: frames arrive rotated by 90 degrees.
        val rotated = frame(part, 480, 480, 20, 235) { x, y -> y to (479 - x) }
        assertEquals(part, QrFrameDecoder().decode(rotated, 480, 480, 480))
    }

    @Test
    fun readsASoftFocusCode() {
        val sharp = frame(part, 480, 480, 20, 235)
        val blurred = ByteArray(sharp.size)
        for (y in 0 until 480) for (x in 0 until 480) {
            var sum = 0
            var count = 0
            for (dy in -1..1) for (dx in -1..1) {
                val nx = x + dx
                val ny = y + dy
                if (nx in 0 until 480 && ny in 0 until 480) {
                    sum += sharp[ny * 480 + nx].toInt() and 255
                    count++
                }
            }
            blurred[y * 480 + x] = (sum / count).toByte()
        }
        assertEquals(part, QrFrameDecoder().decode(blurred, 480, 480, 480))
    }

    @Test
    fun searchesOnlyTheCentredSquareWhenAsked() {
        // 1280x960 frame: the viewfinder shows the centred 960x960 square (x 160..1119).
        val small = "UR:BYTES/HDCXLKAHSSQZWFVSLOFZOE"
        val outside =
            frame(small, 150, 1280, 20, 235, width = 1280, height = 960, left = 0, top = 400)
        assertEquals(small, QrFrameDecoder().decode(outside, 1280, 1280, 960))
        assertNull(QrFrameDecoder().decode(outside, 1280, 1280, 960, centerSquare = true))
        val inside =
            frame(part, 480, 1280, 20, 235, width = 1280, height = 960, left = 400, top = 240)
        assertEquals(part, QrFrameDecoder().decode(inside, 1280, 1280, 960, centerSquare = true))
    }

    @Test
    fun reusesOneDecoderAcrossFrames() {
        val decoder = QrFrameDecoder()
        val noise = ByteArray(320 * 240).also { Random(7).nextBytes(it) }
        assertNull(decoder.decode(noise, 320, 320, 240))
        assertEquals(
            "UR:BYTES/HDCXLKAHSSQZWFVSLOFZOE",
            decoder.decode(
                frame("UR:BYTES/HDCXLKAHSSQZWFVSLOFZOE", 240, 240, 0, 255),
                240,
                240,
                240,
            ),
        )
    }

    @Test
    fun treatsBlankAndNoisyFramesAsEmpty() {
        val decoder = QrFrameDecoder()
        assertNull(decoder.decode(ByteArray(640 * 480), 640, 640, 480))
        assertNull(decoder.decode(ByteArray(640 * 480) { -1 }, 640, 640, 480))
        repeat(20) { seed ->
            val noise = ByteArray(640 * 480).also { Random(seed).nextBytes(it) }
            assertNull(decoder.decode(noise, 640, 640, 480))
        }
    }

    @Test
    fun rejectsTruncationAndOverflowBeforeAllocating() {
        assertNull(QrFrameDecoder().decode(ByteArray(100), 640, 640, 480))
        assertNull(copyLumaPlane(ByteBuffer.allocate(127), 64, 64, 2, ByteArray(0)))
        assertNull(copyLumaPlane(ByteBuffer.allocate(1), Int.MAX_VALUE, 1, 2, ByteArray(0)))
    }

    @Test
    fun copiesAPlaneWhoseLastRowHasNoPadding() {
        // Camera planes usually end right after the last row's pixels, before its padding.
        val padded = frame(part, 480, 512, 20, 235)
        val plane = ByteBuffer.wrap(padded, 0, 512 * 479 + 480).slice()
        val copy = copyLumaPlane(plane, 512, 480, 480, ByteArray(0))!!
        assertEquals(512 * 480, copy.size)
        assertEquals(part, QrFrameDecoder().decode(copy, 512, 480, 480))
    }

    @Test
    fun reusesTheCopyBufferWhenItIsLargeEnough() {
        val into = ByteArray(64 * 48)
        val plane = ByteBuffer.wrap(ByteArray(64 * 48) { 7 })
        assertSame(into, copyLumaPlane(plane, 64, 64, 48, into))
        assertEquals(7, into.last().toInt())
        assertEquals(0, plane.position()) // The camera's buffer is left untouched.
    }
}
