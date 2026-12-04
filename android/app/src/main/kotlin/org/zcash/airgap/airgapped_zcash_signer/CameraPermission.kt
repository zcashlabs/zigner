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

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(if (granted()) "granted" else "denied")
            "request" -> when {
                granted() -> result.success("granted")
                pending != null -> result.error("BUSY", "A camera permission request is already open.", null)
                else -> {
                    pending = result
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
        result.success(when {
            grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED -> "granted"
            grantResults.isEmpty() -> "denied" // The prompt was dismissed without an answer.
            // Android stops showing the prompt after repeated denials; only Settings can grant it then.
            activity.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA) -> "denied"
            else -> "blocked"
        })
        return true
    }

    private fun granted() =
        activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    companion object { private const val REQUEST_CODE = 0x5a51 }
}
