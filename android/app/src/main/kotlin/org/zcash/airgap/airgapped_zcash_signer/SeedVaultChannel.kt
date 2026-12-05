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
import android.security.keystore.KeyPermanentlyInvalidatedException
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
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory

/**
 * All key operations run off the UI thread; every encrypt/decrypt is bound to a
 * CryptoObject. Export and signing decrypt the vault and pass the plaintext
 * straight to Rust ([NativeSigner]); only viewing-key QR parts and signatures
 * come back, so the seed never reaches Flutter.
 *
 * Change detection keeps account 0's incoming viewing keys in a second file
 * under a second auth-per-use key. Unlocking decrypts only that file, never
 * the seed, and loads the keys into Rust; Flutter never sees them. Without
 * the file, unlocking proves authorization as before and reviews are
 * unlabelled.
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
    private val viewFile = AtomicFile(File(activity.noBackupFilesDir, "signer-v1.viewkeys"))
    private val material = SeedMaterial(activity.resources.openRawResource(R.raw.bip39_english)
        .bufferedReader().use { it.readLines() })
    private var draft: ByteArray? = null
    /** Viewing keys derived at setup or repair, waiting to be sealed. Treated like [draft]. */
    private var pendingViewKeys: ByteArray? = null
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
    private val seedWorker = SeedWorker(
        decrypt = { authorized, ciphertext -> VaultCipher.completeAuthorized(authorized as Cipher, ciphertext) },
        native = native,
        clock = SystemClock::elapsedRealtime,
        failureMessage = ::seedFailure,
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
                // A VPN only carries traffic over another network, and can stay
                // registered after airplane mode drops that network: count only
                // the networks underneath it (Bluetooth tethering, Ethernet, …).
                @Suppress("DEPRECATION")
                val linked = connectivity.allNetworks.any { network ->
                    connectivity.getNetworkCapabilities(network)?.let {
                        it.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                            !it.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                    } == true
                }
                val online = wifi || mobileData || linked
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
                        "changeDetection" to (exists && viewKeyPrecheck() is ViewKeyPrecheck.State.Ready),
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
                // Change detection is optional: a device that cannot make the
                // second key still saves the signer, with detection off.
                val viewKeyReady = try {
                    deleteViewKeys() // Leftovers of an earlier signer.
                    verifyKey(keyInfo(viewKey(create = true)))
                    true
                } catch (_: Exception) {
                    false
                }
                val cipher = VaultCipher.encrypt(key)
                authenticate(op, cipher, "Protect your signer") { authorized ->
                    requireEmptyVault()
                    val payload = draft ?: throw VaultUserError("Setup expired.")
                    val encrypted = VaultCipher.completeAuthorized(authorized, payload)
                    val envelope = VaultEnvelope.encode(authorized.iv, encrypted)
                    writeAtomically(file, envelope)
                    // Nonsecret UI metadata is never used to authorize a vault operation.
                    userCheck(metadata.edit().putBoolean("backupChecked", generated && backupConfirmed).commit()) { "Signer saved; could not record setup details. Reopen Zigner." }
                    // The vault is committed; deriving the viewing keys may fail
                    // without undoing it. The native zeroes the payload.
                    val derived = if (viewKeyReady && nativeReady) {
                        try { NativeResults.viewKeys(native.deriveViewKeys(payload, 0)) } catch (_: Throwable) { null }
                    } else null
                    clearDraft()
                    pendingViewKeys = derived
                    mapOf("changeDetection" to if (derived != null) "pending" else "unavailable")
                }
            }
            "sealViewKeys" -> {
                // The second step of setup or repair: one prompt authorizes one
                // encryption of the pending keys under the viewing key.
                userCheck(pendingViewKeys != null) { SEAL_EXPIRED }
                userCheck(file.baseFile.exists()) { "No signer is stored on this device." }
                requireDeviceLock()
                if (viewFile.baseFile.exists()) deleteViewKeys()
                val key = viewKey(create = true)
                verifyKey(keyInfo(key))
                authenticate(op, VaultCipher.sealViewKeys(key), "Turn on change detection") { authorized ->
                    val keys = pendingViewKeys ?: throw VaultUserError(SEAL_EXPIRED)
                    try {
                        val encrypted = VaultCipher.completeAuthorized(authorized, keys, ViewKeyEnvelope.aad)
                        writeAtomically(viewFile, ViewKeyEnvelope.encode(authorized.iv, encrypted))
                        // Label reviews in this session too, without another unlock.
                        if (nativeReady) try { native.loadViewKeys(keys) } catch (_: Throwable) {}
                    } finally {
                        keys.fill(0)
                        pendingViewKeys = null
                    }
                    null
                }
            }
            "prepareViewKeys" -> {
                // Repair, first step: decrypt the vault (like export) and derive
                // the viewing keys. They wait in Kotlin for "sealViewKeys".
                userCheck(nativeReady && probeNative()) { NativeErrors.NOT_READY }
                val checked = precheck()
                if (viewKeyPrecheck() !is ViewKeyPrecheck.State.Ready) deleteViewKeys()
                val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
                val job = SeedJob.DeriveViewKeys { keys -> pendingViewKeys?.fill(0); pendingViewKeys = keys }
                authorizedWork[op.id] = { authorized -> seedWorker.run(op, authorized, checked.ciphertext, job) }
                prompt(op, cipher, "Turn on change detection")
            }
            "unlock" -> {
                // Unlock gates only the UI, so it never decrypts the vault. With
                // change detection on, the prompt authorizes a decryption of the
                // viewing-key file with its own key, which cannot open the vault.
                // Otherwise it proves a fresh authorization of the vault key with
                // an encryption.
                val checked = precheck()
                val view = if (nativeReady && probeNative()) viewKeyPrecheck() else null
                if (view is ViewKeyPrecheck.State.Damaged) deleteViewKeys()
                // A fault on the viewing key must never block unlocking: the
                // vault is separate, so fall back to the proof path.
                val viewCipher = (view as? ViewKeyPrecheck.State.Ready)?.let {
                    try {
                        VaultCipher.openViewKeys(it.key, it.iv)
                    } catch (_: KeyPermanentlyInvalidatedException) {
                        // Android invalidated the viewing key: turn detection off.
                        deleteViewKeys()
                        null
                    } catch (_: Exception) {
                        null // Possibly transient: keep the file for the next unlock.
                    }
                }
                if (view is ViewKeyPrecheck.State.Ready && viewCipher != null) {
                    authenticate(op, viewCipher, "Unlock your signer") { authorized ->
                        val keys = try {
                            VaultCipher.completeAuthorized(authorized, view.ciphertext, ViewKeyEnvelope.aad)
                        } catch (_: AEADBadTagException) {
                            deleteViewKeys()
                            throw VaultUserError(VIEW_KEYS_DAMAGED)
                        } catch (_: Exception) {
                            // Fail this unlock once; the next takes the proof path.
                            deleteViewKeys()
                            throw VaultUserError(NativeErrors.message(NativeErrors.VIEWKEYS))
                        }
                        try {
                            native.loadViewKeys(keys)
                        } catch (_: Throwable) {
                            deleteViewKeys()
                            throw VaultUserError(NativeErrors.message(NativeErrors.VIEWKEYS))
                        } finally {
                            keys.fill(0)
                        }
                        mapOf("changeDetection" to true)
                    }
                } else {
                    authenticate(op, VaultCipher.forPrompt(call.method, checked.key, checked.iv), "Unlock your signer") { authorized ->
                        VaultCipher.completeAuthProof(authorized)
                        mapOf("changeDetection" to false)
                    }
                }
            }
            "erase" -> {
                userRequire(call.argument<String>("confirmation") == "erase") { "Type erase to confirm." }
                val checked = precheck()
                // Erase needs proof of a fresh authorization, not the seed: like unlock,
                // the prompt authorizes an encryption and the vault is never decrypted.
                authenticate(op, VaultCipher.forPrompt(call.method, checked.key, checked.iv), "Erase this signer") { authorized ->
                    VaultCipher.completeAuthProof(authorized)
                    // Destroy the vault key first: any remaining ciphertext is unusable.
                    // Every step runs even if an earlier one fails.
                    EraseSteps.run(listOf(
                        EraseSteps.Step(required = true) { store.deleteEntry(ALIAS) },
                        EraseSteps.Step(required = false) { store.deleteEntry(VIEW_ALIAS) },
                        EraseSteps.Step(required = true) { file.delete(); check(!file.baseFile.exists()) },
                        EraseSteps.Step(required = false) { viewFile.delete() },
                        EraseSteps.Step(required = false) { metadata.edit().clear().commit() },
                        EraseSteps.Step(required = false) { clearViewKeySession() },
                        EraseSteps.Step(required = false) { clearDraft() },
                    ))
                    null
                }
            }
            "practiceBackup" -> {
                val checked = precheck()
                val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
                authenticate(op, cipher, "Check your paper backup") { authorized ->
                    val plaintext = VaultCipher.completeAuthorized(authorized, checked.ciphertext)
                    try {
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
                    } finally { plaintext.fill(0) }
                }
            }
            "exportAccount", "signBatch" -> {
                // Readiness first: no prompt if the signing component cannot run.
                userCheck(nativeReady && probeNative()) { NativeErrors.NOT_READY }
                val request = if (call.method == "signBatch") signRequest(call) else null
                val checked = precheck()
                val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
                val title = if (request == null) "Export viewing key" else "Sign this request"
                val job = if (request == null) SeedJob.Export else SeedJob.Sign(request)
                authorizedWork[op.id] = { authorized -> seedWorker.run(op, authorized, checked.ciphertext, job) }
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
        val reviewDigest = call.argument<String>("reviewDigest")
        userRequire(reviewDigest != null && reviewDigest.matches(DIGEST_HEX)) { "This signing request could not be read. Scan it again." }
        return SignRequest(cbor!!.copyOf(), hexBytes(digest!!), hexBytes(reviewDigest!!))
    }

    private fun hexBytes(hex: String) = ByteArray(hex.length / 2) { hex.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    private fun viewKeyPrecheck(): ViewKeyPrecheck.State<SecretKey> = ViewKeyPrecheck.run(
        exists = { viewFile.baseFile.exists() },
        length = { viewFile.baseFile.length() },
        readFully = { viewFile.readFully() },
        verifiedKey = { viewKey(create = false).also { verifyKey(keyInfo(it)) } },
    )

    /**
     * Turns change detection off: the file, its key and the session keys.
     * Repair (or the next setup) creates fresh ones.
     */
    private fun deleteViewKeys() {
        try { viewFile.delete() } catch (_: Exception) {}
        try { store.deleteEntry(VIEW_ALIAS) } catch (_: Exception) {}
        clearViewKeySession()
    }

    private fun clearViewKeySession() {
        if (nativeReady) try { native.clearViewKeys() } catch (_: Throwable) {}
    }

    private fun writeAtomically(target: AtomicFile, bytes: ByteArray) {
        val stream = target.startWrite()
        try { stream.write(bytes); target.finishWrite(stream) }
        catch (e: Exception) { target.failWrite(stream); throw e }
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

    /** The vault key. It is never created while a vault file exists. */
    private fun key(create: Boolean): SecretKey = key(ALIAS, create && !file.baseFile.exists()) {
        "The signer encryption key is unavailable. Restore from your offline backup."
    }

    /** The viewing-key file's key, with the same protection as the vault key. */
    private fun viewKey(create: Boolean): SecretKey = key(VIEW_ALIAS, create && !viewFile.baseFile.exists()) {
        "Change detection is off on this phone."
    }

    private fun key(alias: String, mayCreate: Boolean, unavailable: () -> String): SecretKey {
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        userCheck(mayCreate, unavailable)
        fun generate(strongBox: Boolean): SecretKey {
            val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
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
        try { verifyKey(keyInfo(key)) } catch (e: Exception) { store.deleteEntry(alias); throw e }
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
                            if (backgrounded) worker.execute { clearDraft(); clearViewKeySession() }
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
            if (op.method in VaultCipher.DECRYPTING || op.method in HANDLES_KEYS) Runtime.getRuntime().gc()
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

    /** Runs on the worker. */
    private fun seedFailure(error: Throwable): String =
        if (error is IllegalStateException && error.message?.startsWith("E_") == true) {
            val code = NativeErrors.code(error)
            // The labels shown were not this signer's: never use these keys again.
            if (code == NativeErrors.REVIEW) deleteViewKeys()
            NativeErrors.message(code)
        } else VaultMessages.safe(error)

    private fun clearDraft() {
        draft?.fill(0); draft = null; challenge = emptyList(); backupConfirmed = false
        pendingViewKeys?.fill(0); pendingViewKeys = null
        debugBackupSkipped = false
        verifiedAnswers = 0; practicing = false; generated = false
    }

    fun onBackground() {
        backgrounded = true
        // A device-credential prompt can stop the Activity; preserve only its in-flight
        // operation. Otherwise abandon uncommitted setup material when leaving the app.
        if (!gate.prompting) worker.execute { clearDraft(); clearViewKeySession() }
        gate.background()
    }

    fun onForeground(activity: Any) {
        backgrounded = false
        gate.foreground(activity)
    }

    fun close() {
        gate.close()
        worker.execute { clearDraft(); clearViewKeySession() }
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
        private const val VIEW_ALIAS = "zigner.view-keys.aes256.v1"
        /** Methods that handle viewing-key plaintext; a best-effort GC follows them. */
        private val HANDLES_KEYS = setOf("unlock", "save", "sealViewKeys")
        const val SEAL_EXPIRED = "This step expired. You can turn on change detection later from a review."
        const val VIEW_KEYS_DAMAGED = "Change detection data failed its integrity check and was removed. Unlock again."
        private const val MAX_BATCH_CBOR_BYTES = 80 * 1024
        private val DIGEST_HEX = Regex("^[0-9a-f]{64}$")
    }
}
