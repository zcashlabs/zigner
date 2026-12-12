package org.zcash.airgap.airgapped_zcash_signer

import android.util.AtomicFile
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import java.security.MessageDigest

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
        val fixture = fixtureRun(activity)
        MethodChannel(messenger, "org.zcash.zigner/self_test").setMethodCallHandler { call, result
            ->
            when (call.method) {
                "nativeReady" -> result.success(selfTest)
                "beginFixtureRun",
                "completeFixtureStart",
                "dropViewFile" -> {
                    try {
                        check(selfTest)
                        when (call.method) {
                            "beginFixtureRun" -> result.success(fixture.begin())
                            "completeFixtureStart" -> {
                                fixture.completeStart()
                                result.success(null)
                            }
                            else -> result.success(fixture.dropViewFile())
                        }
                    } catch (_: Exception) {
                        result.error(
                            "INVALID_FIXTURE_RUN",
                            "The isolated fixture run could not be verified.",
                            null,
                        )
                    }
                }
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

    private fun fixtureRun(activity: FlutterActivity): FixtureRun {
        val request = File(activity.filesDir, "fixture-run-request")
        val record = AtomicFile(File(activity.noBackupFilesDir, "fixture-run-record"))
        val vault = File(activity.noBackupFilesDir, "signer-v1.vault")
        return FixtureRun(
            request = {
                if (request.exists())
                    request.inputStream().use { readBounded(it, 64) }.decodeToString()
                else null
            },
            record = {
                if (record.hasCommittedData()) record.readBounded(128).decodeToString() else null
            },
            persist = { value ->
                val bytes = value.encodeToByteArray()
                val stream = record.startWrite()
                try {
                    stream.write(bytes)
                    stream.fd.sync()
                    record.finishWrite(stream)
                } catch (error: Exception) {
                    record.failWrite(stream)
                    throw error
                }
                check(record.readBounded(128).contentEquals(bytes))
            },
            emptyVault = { storage(activity).values.none { it } },
            vaultDigest = {
                if (!vault.isFile) null
                else {
                    val bytes =
                        vault.inputStream().use {
                            readBounded(it, VaultPrecheck.MAX_VAULT_BYTES.toInt())
                        }
                    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") {
                        "%02x".format(it)
                    }
                }
            },
            deleteViewFile = {
                val file = File(activity.noBackupFilesDir, VIEW_FILE)
                AtomicFile(file).delete()
                file.requireNoVaultArtifacts()
                true
            },
        )
    }

    private fun storage(activity: FlutterActivity): Map<String, Boolean> {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val directory = activity.noBackupFilesDir
        return mapOf(
            "vaultKey" to store.containsAlias("zigner.seed-vault.aes256.v1"),
            "viewKey" to store.containsAlias("zigner.view-keys.aes256.v1"),
            "vaultFile" to hasArtifacts(directory, "signer-v1.vault"),
            "viewFile" to hasArtifacts(directory, VIEW_FILE),
            "eraseMarker" to hasArtifacts(directory, "signer-v1.erase"),
        )
    }

    private fun hasArtifacts(directory: File, name: String) =
        listOf(name, "$name.bak", "$name.new").any { File(directory, it).exists() }

    private const val ISOLATED_APP_ID = "org.zcash.airgap.airgapped_zcash_signer.vault_test"
    private const val VIEW_FILE = "signer-v1.viewkeys"
    private const val SELFTEST_FLAG = 0x100
}
