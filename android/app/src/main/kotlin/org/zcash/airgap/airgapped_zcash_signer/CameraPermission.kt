package org.zcash.airgap.airgapped_zcash_signer

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.SystemClock
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Asks for the camera permission. Answers "granted", "denied" (ask again) or "blocked" (Settings
 * only).
 */
internal class CameraPermission(private val activity: MainActivity) :
    MethodChannel.MethodCallHandler {
    private var pending: MethodChannel.Result? = null
    private var rationaleBefore = false
    private var requestedAt = 0L

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "request" ->
                when {
                    granted() -> result.success("granted")
                    pending != null ->
                        result.error("BUSY", "A camera permission request is already open.", null)
                    else -> {
                        pending = result
                        rationaleBefore =
                            activity.shouldShowRequestPermissionRationale(
                                Manifest.permission.CAMERA
                            )
                        requestedAt = SystemClock.elapsedRealtime()
                        try {
                            activity.requestPermissions(
                                arrayOf(Manifest.permission.CAMERA),
                                REQUEST_CODE,
                            )
                        } catch (_: RuntimeException) {
                            pending = null
                            result.error(
                                "CAMERA_PERMISSION",
                                "Android could not request camera access.",
                                null,
                            )
                        }
                    }
                }
            "openAppSettings" -> {
                activity.startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", activity.packageName, null),
                    )
                )
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val result = pending ?: return true
        pending = null
        val answer =
            classify(
                granted =
                    grantResults.firstOrNull()?.let { it == PackageManager.PERMISSION_GRANTED },
                rationaleBefore = rationaleBefore,
                rationaleAfter =
                    activity.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA),
                answerMillis = SystemClock.elapsedRealtime() - requestedAt,
            )
        result.success(answer.status)
        return true
    }

    fun close() {
        pending = null
    }

    private fun granted() =
        activity.checkSelfPermission(Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED

    internal enum class Answer(val status: String) {
        GRANTED("granted"),
        DENIED("denied"),
        BLOCKED("blocked"),
    }

    companion object {
        private const val REQUEST_CODE = 0x5a51

        /** Faster than anyone can read and dismiss a prompt: no prompt was shown. */
        internal const val NO_PROMPT_MILLIS = 300L

        /**
         * Android sets the rationale flag after one explicit denial and clears it once the prompt
         * is blocked. Dismissing the first prompt and asking while blocked both leave it false; a
         * blocked request answers at once without showing a prompt, so the time to answer tells
         * them apart. [granted] is null when the prompt was cancelled.
         */
        internal fun classify(
            granted: Boolean?,
            rationaleBefore: Boolean,
            rationaleAfter: Boolean,
            answerMillis: Long,
        ): Answer =
            when {
                granted == true -> Answer.GRANTED
                granted == null || rationaleAfter -> Answer.DENIED
                rationaleBefore -> Answer.BLOCKED
                answerMillis < NO_PROMPT_MILLIS -> Answer.BLOCKED
                else -> Answer.DENIED
            }
    }
}
