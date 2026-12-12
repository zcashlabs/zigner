package org.zcash.airgap.airgapped_zcash_signer

import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore

/** The integration driver's only route to [NativeFaults] (self-test variant only). */
object SelfTestChannel {
    // The published 256-bit all-zero BIP-39 test vector.
    @JvmStatic fun creationEntropy() = ByteArray(32)

    @JvmStatic
    fun register(activity: FlutterActivity, messenger: BinaryMessenger) {
        check(activity.packageName == ISOLATED_APP_ID)
        // Loads the library first, which binds the fault natives in JNI_OnLoad.
        // The bad-registration build cannot load the library at all.
        val selfTest =
            try {
                (NativeSigner.abiVersion() and SELFTEST_FLAG) != 0
            } catch (_: Throwable) {
                false
            }
        if (selfTest) NativeFaults.watchCheckpoints(activity.filesDir)
        MethodChannel(messenger, "org.zcash.zigner/self_test").setMethodCallHandler { call, result
            ->
            when (call.method) {
                "nativeReady" -> result.success(selfTest)
                "dropViewFile" ->
                    result.success(selfTest && File(activity.noBackupFilesDir, VIEW_FILE).delete())
                "storage" -> result.success(storage(activity))
                "setFault" -> {
                    val fault = call.argument<Int>("fault") ?: NativeFaults.NONE
                    if (!selfTest || fault !in NativeFaults.NONE..NativeFaults.CHECKPOINT) {
                        result.error(
                            "INVALID_SELF_TEST",
                            "Invalid fault or unavailable native hooks.",
                            null,
                        )
                    } else {
                        NativeFaults.setFault(fault)
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun storage(activity: FlutterActivity): Map<String, Boolean> {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val directory = activity.noBackupFilesDir
        return mapOf(
            "vaultKey" to store.containsAlias("zigner.seed-vault.aes256.v1"),
            "viewKey" to store.containsAlias("zigner.view-keys.aes256.v1"),
            "vaultFile" to File(directory, "signer-v1.vault").exists(),
            "viewFile" to File(directory, VIEW_FILE).exists(),
            "eraseMarker" to File(directory, "signer-v1.erase").exists(),
        )
    }

    private const val ISOLATED_APP_ID = "org.zcash.airgap.airgapped_zcash_signer.vault_test"
    private const val VIEW_FILE = "signer-v1.viewkeys"
    private const val SELFTEST_FLAG = 0x100
}
