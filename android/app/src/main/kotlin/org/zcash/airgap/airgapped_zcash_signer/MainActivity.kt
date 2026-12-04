package org.zcash.airgap.airgapped_zcash_signer

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import android.view.MotionEvent

class MainActivity : FlutterActivity() {
    private var vault: SeedVaultChannel? = null
    private var cameraPermission: CameraPermission? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (Build.VERSION.SDK_INT >= 31) window.setHideOverlayWindows(true)
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        vault = SeedVaultChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        if (BuildConfig.VAULT_SELF_TEST) {
            // Exists only in the isolated self-test variant (src/vaultTest).
            Class.forName("org.zcash.airgap.airgapped_zcash_signer.SelfTestChannel")
                .getMethod("register", FlutterActivity::class.java, io.flutter.plugin.common.BinaryMessenger::class.java)
                .invoke(null, this, flutterEngine.dartExecutor.binaryMessenger)
        }
        cameraPermission = CameraPermission(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "org.zcash.zigner/camera_permission")
            .setMethodCallHandler(cameraPermission)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            QrCameraViewFactory.VIEW_TYPE,
            QrCameraViewFactory(this, flutterEngine.dartExecutor.binaryMessenger),
        )
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (cameraPermission?.onRequestPermissionsResult(requestCode, grantResults) != true) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    override fun onStart() { super.onStart(); vault?.onForeground(this) }
    override fun onStop() { vault?.onBackground(); super.onStop() }
    override fun onDestroy() { vault?.close(); super.onDestroy() }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (event.flags and (MotionEvent.FLAG_WINDOW_IS_OBSCURED or MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED) != 0) return false
        return super.dispatchTouchEvent(event)
    }
}
