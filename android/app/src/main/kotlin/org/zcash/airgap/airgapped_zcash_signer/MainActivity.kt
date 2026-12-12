package org.zcash.airgap.airgapped_zcash_signer

import android.os.Build
import android.os.Bundle
import android.view.MotionEvent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var vault: SeedVaultChannel? = null
    private var cameraPermission: CameraPermission? = null
    private var permissionChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (Build.VERSION.SDK_INT >= 31) window.setHideOverlayWindows(true)
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        vault =
            if (BuildConfig.VAULT_SELF_TEST) {
                // This implementation exists only in the isolated debug build.
                val hooks = Class.forName("org.zcash.airgap.airgapped_zcash_signer.SelfTestChannel")
                hooks
                    .getMethod("register", FlutterActivity::class.java, BinaryMessenger::class.java)
                    .invoke(null, this, messenger)
                val fixture = hooks.getMethod("creationEntropy")
                SeedVaultChannel(
                    this,
                    messenger,
                    createEntropy = { fixture.invoke(null) as ByteArray },
                )
            } else {
                SeedVaultChannel(this, messenger)
            }
        cameraPermission = CameraPermission(this)
        permissionChannel =
            MethodChannel(messenger, "org.zcash.zigner/camera_permission").also {
                it.setMethodCallHandler(cameraPermission)
            }
        flutterEngine.platformViewsController.registry.registerViewFactory(
            QrCameraViewFactory.VIEW_TYPE,
            QrCameraViewFactory(this, flutterEngine.dartExecutor.binaryMessenger),
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (cameraPermission?.onRequestPermissionsResult(requestCode, grantResults) != true) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    override fun onStart() {
        super.onStart()
        vault?.onForeground(this)
    }

    override fun onStop() {
        vault?.onBackground()
        super.onStop()
    }

    override fun onDestroy() {
        permissionChannel?.setMethodCallHandler(null)
        cameraPermission?.close()
        vault?.close()
        super.onDestroy()
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (
            event.flags and
                (MotionEvent.FLAG_WINDOW_IS_OBSCURED or
                    MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED) != 0
        )
            return false
        return super.dispatchTouchEvent(event)
    }
}
