package org.zcash.airgap.airgapped_zcash_signer

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Asks for the camera permission. Answers "granted", "denied" (ask again) or "blocked" (Settings only). */
internal class CameraPermission(private val activity: MainActivity) : MethodChannel.MethodCallHandler {
    private var pending: MethodChannel.Result? = null
    private var rationaleBefore = false
    private var unclearDenial = false

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "request" -> when {
                granted() -> result.success("granted")
                pending != null -> result.error("BUSY", "A camera permission request is already open.", null)
                else -> {
                    pending = result
                    rationaleBefore = activity.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)
                    activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), REQUEST_CODE)
                }
            }
            "openAppSettings" -> {
                activity.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", activity.packageName, null)))
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val result = pending ?: return true
        pending = null
        val answer = classify(
            granted = grantResults.firstOrNull()?.let { it == PackageManager.PERMISSION_GRANTED },
            rationaleBefore = rationaleBefore,
            rationaleAfter = activity.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA),
            unclearDenialBefore = unclearDenial,
        )
        unclearDenial = answer == Answer.UNCLEAR_DENIAL
        result.success(answer.status)
        return true
    }

    private fun granted() =
        activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    internal enum class Answer(val status: String) {
        GRANTED("granted"),
        DENIED("denied"),
        /** Dismissed for the first time, or blocked earlier: Android cannot tell these apart. */
        UNCLEAR_DENIAL("denied"),
        BLOCKED("blocked"),
    }

    companion object {
        private const val REQUEST_CODE = 0x5a51

        /**
         * Android shows the rationale flag after one explicit denial and clears it once the
         * prompt is blocked. Dismissing the first prompt and an already blocked prompt both
         * leave it false, so a second such answer in a row is taken as blocked.
         * [granted] is null when the prompt was cancelled without a result.
         */
        internal fun classify(
            granted: Boolean?,
            rationaleBefore: Boolean,
            rationaleAfter: Boolean,
            unclearDenialBefore: Boolean,
        ): Answer = when {
            granted == true -> Answer.GRANTED
            granted == null || rationaleAfter -> Answer.DENIED
            rationaleBefore -> Answer.BLOCKED
            unclearDenialBefore -> Answer.BLOCKED
            else -> Answer.UNCLEAR_DENIAL
        }
    }
}
