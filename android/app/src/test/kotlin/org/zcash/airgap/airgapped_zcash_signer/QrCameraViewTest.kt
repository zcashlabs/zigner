package org.zcash.airgap.airgapped_zcash_signer

import androidx.camera.core.CameraState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class QrCameraViewTest {
    @Test
    fun diagnosticsNeverLogAPayload() {
        assertEquals(
            "part 12-9 (29 chars)",
            QrCameraView.partLabel("UR:ZCASH-SIGN-BATCH/12-9/LPBT"),
        )
        // A single-part request: the text after the type is the whole payload.
        assertEquals(
            "a code (32 chars)",
            QrCameraView.partLabel("UR:ZCASH-SIGN-BATCH/LPBTAHSBCXFH"),
        )
        assertEquals("a code (19 chars)", QrCameraView.partLabel("https://x.test/1-2/"))
        assertEquals("a code (5 chars)", QrCameraView.partLabel("hello"))
    }

    @Test
    fun cameraErrorsExplainWhatToDo() {
        val inUse = "Another app is using the camera. Close it to scan."
        assertEquals(inUse, QrCameraView.problemFor(CameraState.ERROR_CAMERA_IN_USE))
        assertEquals(inUse, QrCameraView.problemFor(CameraState.ERROR_MAX_CAMERAS_IN_USE))
        assertTrue(
            QrCameraView.problemFor(CameraState.ERROR_CAMERA_DISABLED).contains("turned off")
        )
        assertEquals(
            "The camera stopped. Retrying…",
            QrCameraView.problemFor(CameraState.ERROR_OTHER_RECOVERABLE_ERROR),
        )
        assertEquals(
            "The camera stopped working.",
            QrCameraView.problemFor(CameraState.ERROR_CAMERA_FATAL_ERROR),
        )
        assertEquals(
            "The camera stopped working.",
            QrCameraView.problemFor(CameraState.ERROR_STREAM_CONFIG),
        )
    }
}
