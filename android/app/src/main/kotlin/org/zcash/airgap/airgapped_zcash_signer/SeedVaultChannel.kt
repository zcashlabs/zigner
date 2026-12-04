package org.zcash.airgap.airgapped_zcash_signer

import android.app.KeyguardManager
import android.content.pm.PackageManager
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.telephony.TelephonyManager
import android.provider.Settings
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.AtomicFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory

/**
 * All key operations run off the UI thread; every encrypt/decrypt is bound to a
 * CryptoObject. Export and signing decrypt the vault and pass the plaintext
 * straight to Rust ([NativeSigner]); only viewing-key QR parts and signatures
 * come back, so the seed never reaches Flutter.
 */
internal class SeedVaultChannel(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
    private val native: NativeSignerApi = ProductionNativeSigner,
) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val channel = MethodChannel(messenger, NAME, VaultMethodCodec())
    private val store get() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private val file = AtomicFile(File(activity.noBackupFilesDir, "signer-v1.vault"))
    private val material = SeedMaterial(activity.resources.openRawResource(R.raw.bip39_english)
        .bufferedReader().use { it.readLines() })
    private var draft: ByteArray? = null
    private var challenge = emptyList<Int>()
    private var backupConfirmed = false
    private var debugBackupSkipped = false
    private var verifiedAnswers = 0
    private var practicing = false
    private var generated = false
    private val metadata = activity.getSharedPreferences("zigner-vault-metadata", android.content.Context.MODE_PRIVATE)
    private val preferences = activity.getSharedPreferences("zigner-display", android.content.Context.MODE_PRIVATE)
    @Volatile private var nativeReady = false
    @Volatile private var backgrounded = false
    private val gate = OperationGate(
        clock = SystemClock::elapsedRealtime,
        schedule = { delay, task -> main.postDelayed(task, delay) },
        authorizationEndedSignal = { opId, authorized ->
            channel.invokeMethod("authorizationEnded", mapOf("opId" to opId, "authorized" to authorized))
        },
        dispatch = ::runAuthorized,
    )
    private val exportSign = ExportSignWorker(
        decrypt = { authorized, ciphertext -> VaultCipher.completeAuthorized(authorized as Cipher, ciphertext) },
        native = native,
        clock = SystemClock::elapsedRealtime,
        failureMessage = ::exportSignFailure,
    )
    /** Work to run after authorization, by operation id. Worker-thread writes, read on the worker. */
    private val authorizedWork = java.util.concurrent.ConcurrentHashMap<Int, (Any) -> Outcome>()

    init {
        channel.setMethodCallHandler(this)
        // Native readiness is established before any authentication or decrypt.
        worker.execute { nativeReady = probeNative() }
    }

    private fun probeNative(): Boolean = try {
        native.abiVersion() == BuildConfig.EXPECTED_NATIVE_ABI
    } catch (_: Throwable) {
        false
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val op = gate.reserve(call.method, call.argument<Int>("opId"), ChannelReply(result))
        if (op == null) {
            result.error("BUSY", "Finish or cancel the Android authentication first.", null)
            return
        }
        worker.execute {
            try {
                handle(op, call)
            } catch (error: Throwable) {
                finish(op, failure(error))
            }
        }
    }

    private fun handle(op: Operation, call: MethodCall) {
        when (call.method) {
            "selfTestApplicationId" -> {
                userCheck(BuildConfig.BUILD_TYPE == "debug" && BuildConfig.DEBUG &&
                    activity.packageName == "org.zcash.airgap.airgapped_zcash_signer.vault_test") {
                    "Vault authentication tests require the isolated debug application."
                }
                succeed(op, activity.packageName)
            }
            "appearance" -> succeed(op, preferences.getString("appearance", "system"))
            "setAppearance" -> {
                val mode = call.argument<String>("mode")
                userRequire(mode in listOf("light", "dark", "system")) { "Choose a supported appearance." }
                userCheck(preferences.edit().putString("appearance", mode).commit()) { "Could not save appearance." }
                succeed(op, null)
            }
            "finishIntro" -> {
                userCheck(preferences.edit().putBoolean("introSeen", true).commit()) { "Could not save intro progress." }
                succeed(op, null)
            }
            "connections" -> {
                val airplane = Settings.Global.getInt(
                    activity.contentResolver, Settings.Global.AIRPLANE_MODE_ON, 0
                ) == 1
                val wifi = activity.applicationContext.getSystemService(WifiManager::class.java)
                    ?.isWifiEnabled == true
                val mobileData = !airplane && try {
                    activity.getSystemService(TelephonyManager::class.java)?.isDataEnabled == true
                } catch (_: UnsupportedOperationException) {
                    false
                } catch (_: IllegalStateException) {
                    false
                }
                val connectivity = activity.getSystemService(ConnectivityManager::class.java)
                val network = connectivity.getNetworkCapabilities(connectivity.activeNetwork)
                val online = wifi || mobileData ||
                    network?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
                succeed(op, mapOf("airplane" to airplane, "online" to online, "wifi" to wifi))
            }
            "openQuickSettings" -> main.post {
                val outcome = try {
                    activity.startActivity(Intent(Settings.ACTION_AIRPLANE_MODE_SETTINGS))
                    Outcome.Success(null)
                } catch (e: Exception) { failure(e) }
                gate.complete(op, outcome)
            }
            "status" -> {
                val exists = file.baseFile.exists()
                val screenLock = activity.getSystemService(KeyguardManager::class.java).isDeviceSecure
                try {
                    requireDeviceLock()
                    val info = keyInfo(key(create = !exists))
                    verifyKey(info)
                    succeed(op, mapOf("hasSigner" to exists, "ready" to true,
                        "protection" to protection(info),
                        "backupChecked" to metadata.getBoolean("backupChecked", false),
                        "version" to BuildConfig.VERSION_NAME,
                        "screenLock" to screenLock,
                        "introSeen" to preferences.getBoolean("introSeen", false),
                        "internetPermission" to (activity.checkSelfPermission(android.Manifest.permission.INTERNET) == PackageManager.PERMISSION_GRANTED)))
                } catch (e: Exception) {
                    succeed(op, mapOf("hasSigner" to exists, "ready" to false,
                        "protection" to "unavailable", "error" to VaultMessages.safe(e),
                        "backupChecked" to metadata.getBoolean("backupChecked", false),
                        "version" to BuildConfig.VERSION_NAME,
                        "screenLock" to screenLock,
                        "introSeen" to preferences.getBoolean("introSeen", false),
                        "internetPermission" to (activity.checkSelfPermission(android.Manifest.permission.INTERNET) == PackageManager.PERMISSION_GRANTED)))
                }
            }
            "generate" -> {
                requireEmptyVault()
                requireDeviceLock()
                verifyKey(keyInfo(key(create = true)))
                clearDraft()
                val entropy = ByteArray(32).also { SecureRandom().nextBytes(it) }
                try {
                    val words = material.mnemonic(entropy)
                    draft = material.pack(entropy, call.argument<String>("passphrase") ?: "")
                    challenge = words.indices.toMutableList().also {
                        java.util.Collections.shuffle(it, SecureRandom())
                    }.take(3).sorted()
                    generated = true
                    succeed(op, mapOf("words" to words, "challenge" to challenge,
                        "questions" to material.questions(entropy, challenge)))
                } finally { entropy.fill(0) }
            }
            "inspectPhrase" -> succeed(op, material.inspect(call.argument<String>("mnemonic") ?: ""))
            "checkBackupWord" -> {
                val payload = draft ?: throw VaultUserError("Your backup check expired. Start again.")
                val index = call.argument<Int>("question") ?: -1
                userRequire(index == verifiedAnswers && index in challenge.indices) { "Answer the current backup question." }
                val entropy = payload.copyOfRange(1, 1 + (payload[0].toInt() and 255))
                try {
                    val correct = material.mnemonic(entropy)[challenge[index]] == call.argument<String>("word")
                    if (correct) verifiedAnswers++
                    val complete = verifiedAnswers == 3
                    if (complete) {
                        backupConfirmed = true
                        if (practicing) {
                            userCheck(metadata.edit().putBoolean("backupChecked", true).commit()) { "Could not record your backup check." }
                            clearDraft()
                        }
                    }
                    succeed(op, mapOf("correct" to correct, "complete" to complete))
                } finally { entropy.fill(0) }
            }
            "restartBackupCheck" -> {
                userCheck(generated && draft != null) { "Generate your recovery phrase first." }
                verifiedAnswers = 0
                backupConfirmed = false
                debugBackupSkipped = false
                succeed(op, null)
            }
            "skipBackupCheckForDebug" -> {
                BackupPolicy.requireDebugSkipAllowed(BuildConfig.BUILD_TYPE, BuildConfig.DEBUG)
                requireEmptyVault()
                userCheck(generated && draft != null && !practicing) { "Generate your recovery phrase first." }
                debugBackupSkipped = true
                succeed(op, null)
            }
            "openSecuritySettings" -> main.post {
                val outcome = try {
                    activity.startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS)); Outcome.Success(null)
                } catch (e: Exception) { failure(e) }
                gate.complete(op, outcome)
            }
            "prepareImport" -> {
                requireEmptyVault()
                requireDeviceLock()
                verifyKey(keyInfo(key(create = true)))
                clearDraft()
                val entropy = material.entropy(call.argument<String>("mnemonic") ?: "")
                try { draft = material.pack(entropy, call.argument<String>("passphrase") ?: "") }
                finally { entropy.fill(0) }
                backupConfirmed = true
                succeed(op, null)
            }
            "confirmBackup" -> {
                val payload = draft ?: throw VaultUserError("Generate your recovery phrase first.")
                val entropy = payload.copyOfRange(1, 1 + (payload[0].toInt() and 255))
                try {
                    val words = material.mnemonic(entropy)
                    val answers = call.argument<List<String>>("answers") ?: emptyList()
                    backupConfirmed = challenge.size == 3 && answers.size == 3 &&
                        challenge.indices.all { answers[it].trim().lowercase(java.util.Locale.ROOT) == words[challenge[it]] }
                    userRequire(backupConfirmed) { "Those words do not match. Check your written backup and try again." }
                    succeed(op, null)
                } finally { entropy.fill(0) }
            }
            "discardDraft" -> { clearDraft(); succeed(op, null) }
            "save" -> {
                requireEmptyVault()
                BackupPolicy.requireCanSave(backupConfirmed, debugBackupSkipped, BuildConfig.BUILD_TYPE, BuildConfig.DEBUG)
                userCheck(draft != null) { "Your setup session expired. Start again." }
                requireDeviceLock()
                val key = key(create = true)
                verifyKey(keyInfo(key))
                val cipher = VaultCipher.encrypt(key)
                authenticate(op, cipher, "Protect your signer") { authorized ->
                    requireEmptyVault()
                    val encrypted = VaultCipher.completeAuthorized(authorized, draft ?: throw VaultUserError("Setup expired."))
                    val envelope = VaultEnvelope.encode(authorized.iv, encrypted)
                    val stream = file.startWrite()
                    try { stream.write(envelope); file.finishWrite(stream) }
                    catch (e: Exception) { file.failWrite(stream); throw e }
                    // Nonsecret UI metadata is never used to authorize a vault operation.
                    userCheck(metadata.edit().putBoolean("backupChecked", generated && backupConfirmed).commit()) { "Signer saved; could not record setup details. Reopen Zigner." }
                    clearDraft()
                    null
                }
            }
            "unlock" -> {
                // Unlock gates only the UI, so it does not decrypt the vault: it proves
                // a fresh authorization of the same auth-per-use key with an encryption.
                val checked = precheck()
                authenticate(op, VaultCipher.unlockProof(checked.key), "Unlock your signer") { authorized ->
                    VaultCipher.completeUnlockProof(authorized)
                    null
                }
            }
            "practiceBackup", "erase" -> {
                if (call.method == "erase") userRequire(call.argument<String>("confirmation") == "erase") { "Type erase to confirm." }
                val checked = precheck()
                val cipher = VaultCipher.decrypt(checked.key, checked.iv)
                val title = if (call.method == "erase") "Erase this signer" else "Check your paper backup"
                authenticate(op, cipher, title) { authorized ->
                    val plaintext = VaultCipher.completeAuthorized(authorized, checked.ciphertext)
                    try {
                        if (call.method == "erase") {
                            // Destroy the hardware key first. Any remaining ciphertext is unusable.
                            store.deleteEntry(ALIAS)
                            file.delete()
                            metadata.edit().clear().commit()
                            clearDraft()
                            null
                        } else {
                            clearDraft()
                            val size = plaintext[0].toInt() and 255
                            userRequire(size in 16..32 && size % 4 == 0 && plaintext.size >= size + 1) { "Invalid signer data." }
                            val entropy = plaintext.copyOfRange(1, size + 1)
                            try {
                                draft = material.pack(entropy, "")
                                practicing = true
                                challenge = material.mnemonic(entropy).indices.toMutableList().also {
                                    java.util.Collections.shuffle(it, SecureRandom())
                                }.take(3).sorted()
                                mapOf("questions" to material.questions(entropy, challenge))
                            } finally { entropy.fill(0) }
                        }
                    } finally { plaintext.fill(0) }
                }
            }
            "exportAccount", "signBatch" -> {
                // Readiness first: no prompt if the signing component cannot run.
                userCheck(nativeReady && probeNative()) { NativeErrors.NOT_READY }
                val request = if (call.method == "signBatch") signRequest(call) else null
                val checked = precheck()
                val cipher = VaultCipher.decrypt(checked.key, checked.iv)
                val title = if (request == null) "Export viewing key" else "Sign this request"
                authorizedWork[op.id] = { authorized -> exportSign.run(op, authorized, checked.ciphertext, request) }
                prompt(op, cipher, title)
            }
            else -> finish(op, Outcome.NotImplemented)
        }
    }

    /** Validates the non-secret signing request before any prompt. */
    private fun signRequest(call: MethodCall): SignRequest {
        val cbor = call.argument<ByteArray>("cbor")
        userRequire(cbor != null && cbor.size in 1..MAX_BATCH_CBOR_BYTES) { "This signing request could not be read. Scan it again." }
        val digest = call.argument<String>("requestDigest")
        userRequire(digest != null && digest.matches(DIGEST_HEX)) { "This signing request could not be read. Scan it again." }
        return SignRequest(cbor!!.copyOf(), ByteArray(32) { digest!!.substring(it * 2, it * 2 + 2).toInt(16).toByte() })
    }

    private fun precheck(): VaultPrecheck.Checked<SecretKey> = VaultPrecheck.run(
        exists = { file.baseFile.exists() },
        requireDeviceLock = ::requireDeviceLock,
        verifiedKey = { key(create = false).also { verifyKey(keyInfo(it)) } },
        length = { file.baseFile.length() },
        readFully = { file.readFully() },
    )

    private fun requireEmptyVault() {
        userCheck(!file.baseFile.exists()) { "A signer already exists. It will not be overwritten." }
    }

    private fun requireDeviceLock() {
        userCheck(activity.getSystemService(KeyguardManager::class.java).isDeviceSecure) {
            "Set a device PIN, password, or pattern in Android Settings before continuing."
        }
    }

    private fun key(create: Boolean): SecretKey {
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        userCheck(create && !file.baseFile.exists()) {
            "The signer encryption key is unavailable. Restore from your offline backup."
        }
        fun generate(strongBox: Boolean): SecretKey {
            val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
                .setUserAuthenticationRequired(true)
                .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL)
                .setIsStrongBoxBacked(strongBox)
            // Android 12–14 have documented unlocked-device-key bugs. Authentication still
            // applies on those releases; add the extra lock-state constraint on Android 15+.
            if (Build.VERSION.SDK_INT >= 35) spec.setUnlockedDeviceRequired(true)
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                init(spec.build()); generateKey()
            }
        }
        val key = if (activity.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)) {
            try { generate(true) } catch (_: StrongBoxUnavailableException) { generate(false) }
        } else generate(false)
        try { verifyKey(keyInfo(key)) } catch (e: Exception) { store.deleteEntry(ALIAS); throw e }
        return key
    }

    private fun keyInfo(key: SecretKey): KeyInfo = SecretKeyFactory.getInstance(key.algorithm, "AndroidKeyStore")
        .getKeySpec(key, KeyInfo::class.java) as KeyInfo

    @Suppress("DEPRECATION")
    private fun verifyKey(info: KeyInfo) {
        val hardware = if (Build.VERSION.SDK_INT >= 31) {
            info.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX ||
                info.securityLevel == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT
        } else info.isInsideSecureHardware
        userCheck(hardware && info.keySize == 256 && info.isUserAuthenticationRequired &&
            info.userAuthenticationType == (KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL) &&
            info.isUserAuthenticationRequirementEnforcedBySecureHardware &&
            info.userAuthenticationValidityDurationSeconds <= 0) {
            "This device cannot provide authenticated hardware-backed seed protection."
        }
    }

    private fun protection(info: KeyInfo): String = if (Build.VERSION.SDK_INT >= 31 &&
        info.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX) "strongbox" else "tee"

    /** Shows the system prompt for a method other than export or signing. */
    private fun authenticate(op: Operation, cipher: Cipher, title: String, work: (Cipher) -> Any?) {
        authorizedWork[op.id] = { authorized -> Outcome.Success(work(authorized as Cipher)) }
        prompt(op, cipher, title)
    }

    /**
     * The prompt's cancellation signal and callback belong to [op]: a callback
     * for an operation that is no longer current does nothing, so a late error
     * from an old prompt can never affect a newer one.
     */
    private fun prompt(op: Operation, cipher: Cipher, title: String) = main.post {
        val signal = CancellationSignal()
        if (!gate.beginPrompt(op, Cancellable { signal.cancel() })) {
            authorizedWork.remove(op.id)
            return@post
        }
        try {
            BiometricPrompt.Builder(activity)
                .setTitle(title)
                .setSubtitle("Use your fingerprint or device screen lock")
                .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL)
                .setConfirmationRequired(true)
                .build()
                .authenticate(BiometricPrompt.CryptoObject(cipher), signal, activity.mainExecutor,
                    object : BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(auth: BiometricPrompt.AuthenticationResult) {
                            if (gate.current !== op) return
                            val authorized = auth.cryptoObject?.cipher
                            if (authorized == null) {
                                gate.complete(op, Outcome.Failure("VAULT_ERROR", "Authentication did not authorize the vault."))
                                return
                            }
                            gate.authenticationSucceeded(op, authorized,
                                auth.authenticationType == BiometricPrompt.AUTHENTICATION_RESULT_TYPE_DEVICE_CREDENTIAL)
                        }

                        override fun onAuthenticationError(code: Int, message: CharSequence) {
                            if (gate.current !== op) return
                            if (backgrounded) worker.execute { clearDraft() }
                            // Never include raw platform/crypto exceptions or secret arguments.
                            gate.authenticationError(op)
                        }
                    })
        } catch (error: Throwable) {
            gate.complete(op, failure(error))
        }
    }

    /** Called by the gate (main thread) once the operation may use its authorization. */
    private fun runAuthorized(op: Operation, authorized: Any) {
        worker.execute {
            val work = authorizedWork.remove(op.id)
            val outcome = try {
                work?.invoke(authorized) ?: Outcome.Interrupted
            } catch (error: Throwable) {
                failure(error)
            }
            finish(op, outcome)
            // Best effort, after the result is dispatched so the reservation is not extended.
            if (op.method in DECRYPTING) Runtime.getRuntime().gc()
        }
    }

    private fun succeed(op: Operation, value: Any?) = finish(op, Outcome.Success(value))

    private fun finish(op: Operation, outcome: Outcome) {
        main.post {
            authorizedWork.remove(op.id)
            gate.complete(op, outcome)
        }
    }

    private fun failure(error: Throwable) = Outcome.Failure("VAULT_ERROR", VaultMessages.safe(error))

    private fun exportSignFailure(error: Throwable): String =
        if (error is IllegalStateException && error.message?.startsWith("E_") == true) {
            NativeErrors.message(NativeErrors.code(error))
        } else VaultMessages.safe(error)

    private fun clearDraft() {
        draft?.fill(0); draft = null; challenge = emptyList(); backupConfirmed = false
        debugBackupSkipped = false
        verifiedAnswers = 0; practicing = false; generated = false
    }

    fun onBackground() {
        backgrounded = true
        // A device-credential prompt can stop the Activity; preserve only its in-flight
        // operation. Otherwise abandon uncommitted setup material when leaving the app.
        if (!gate.prompting) worker.execute { clearDraft() }
        gate.background()
    }

    fun onForeground(activity: Any) {
        backgrounded = false
        gate.foreground(activity)
    }

    fun close() {
        gate.close()
        worker.execute { clearDraft() }
        worker.shutdown()
    }

    private class ChannelReply(private val result: MethodChannel.Result) : Reply {
        override fun success(value: Any?) = result.success(value)
        override fun error(code: String, message: String) = result.error(code, message, null)
        override fun notImplemented() = result.notImplemented()
    }

    companion object {
        const val NAME = "org.zcash.zigner/seed_vault"
        private const val ALIAS = "zigner.seed-vault.aes256.v1"
        private const val MAX_BATCH_CBOR_BYTES = 80 * 1024
        private val DIGEST_HEX = Regex("^[0-9a-f]{64}$")
        private val DECRYPTING = setOf("exportAccount", "signBatch", "practiceBackup", "erase")

    }
}
