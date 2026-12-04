package org.zcash.airgap.airgapped_zcash_signer

import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** The integration driver's only route to [NativeFaults] (self-test variant only). */
object SelfTestChannel {
    @JvmStatic
    fun register(activity: FlutterActivity, messenger: BinaryMessenger) {
        // Loads the library first, which binds the fault natives in JNI_OnLoad.
        // The bad-registration build cannot load the library at all.
        val selfTest = try {
            (NativeSigner.abiVersion() and SELFTEST_FLAG) != 0
        } catch (_: Throwable) {
            false
        }
        if (selfTest) NativeFaults.watchCheckpoints(activity.filesDir)
        MethodChannel(messenger, "org.zcash.zigner/self_test").setMethodCallHandler { call, result ->
            when (call.method) {
                "setFault" -> {
                    check(selfTest) { "The native library has no self-test hooks." }
                    NativeFaults.setFault(call.argument<Int>("fault") ?: NativeFaults.NONE)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private const val SELFTEST_FLAG = 0x100
}
