package org.zcash.airgap.airgapped_zcash_signer

import android.app.KeyguardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.telephony.TelephonyManager
import android.provider.Settings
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
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory

/**
 * All key operations run off the UI thread; every encrypt/decrypt is bound to a CryptoObject.
 * Export and signing decrypt the vault and pass the plaintext straight to Rust ([NativeSigner]);
 * only viewing-key QR parts and signatures come back, so the seed never reaches Flutter.
 *
 * Change detection keeps account 0's incoming viewing keys in a second file under a second
 * auth-per-use key. Unlocking decrypts only that file, never the seed, and loads the keys into
 * Rust; Flutter never sees them. Without the file, unlocking proves authorization as before and
 * reviews are unlabelled.
 */
internal class SeedVaultChannel(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
    private val native: NativeSignerApi = ProductionNativeSigner,
    private val createEntropy: () -> ByteArray = {
        ByteArray(32).also { SecureRandom().nextBytes(it) }
    },
) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())
    // One reserved operation plus at most one coalesced lifecycle cleanup.
    private val worker =
        java.util.concurrent.ThreadPoolExecutor(
            1,
            1,
            0,
            java.util.concurrent.TimeUnit.MILLISECONDS,
            java.util.concurrent.ArrayBlockingQueue(3),
            { run -> Thread(run, "zigner-vault") },
        )
    private val cleanupQueued = java.util.concurrent.atomic.AtomicBoolean(false)
    private val channel = MethodChannel(messenger, NAME, VaultMethodCodec())
    private val store
        get() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private val file = AtomicFile(File(activity.noBackupFilesDir, "signer-v1.vault"))
    private val eraseMarker = AtomicFile(File(activity.noBackupFilesDir, "signer-v1.erase"))
    private val viewFile = AtomicFile(File(activity.noBackupFilesDir, "signer-v1.viewkeys"))
    private val material =
        SeedMaterial(
            activity.resources.openRawResource(R.raw.bip39_english).bufferedReader().use {
                it.readLines()
            }
        )

    private val drafts = VaultDrafts()
    private val metadata =
        activity.getSharedPreferences("zigner-vault-metadata", android.content.Context.MODE_PRIVATE)
    private val preferences = activity.getSharedPreferences("zigner-display", android.content.Context.MODE_PRIVATE)
    private val eraseCoordinator =
        EraseCoordinator(
            markerExists = { eraseMarker.hasCommittedData() },
            persistMarker = { writeAtomically(eraseMarker, byteArrayOf(1)) },
            verifyMarker = { check(eraseMarker.readBounded(1).contentEquals(byteArrayOf(1))) },
            removeMarker = { deleteVaultFile(eraseMarker) },
            deleteArtifacts =
                listOf(
                    { deleteKey(ALIAS) },
                    { deleteKey(VIEW_ALIAS) },
                    { deleteVaultFile(file) },
                    { deleteVaultFile(viewFile) },
                    { if (nativeReady) native.clearViewKeys() },
                    drafts::clearDraft,
                ),
            clearMetadata = { check(metadata.edit().clear().commit()) },
        )

    @Volatile private var nativeReady = false
    @Volatile private var backgrounded = false
    private val gate =
        OperationGate(
            clock = SystemClock::elapsedRealtime,
            schedule = { delay, task -> main.postDelayed(task, delay) },
            authorizationEndedSignal = { opId, authorized ->
                channel.invokeMethod(
                    "authorizationEnded",
                    mapOf("opId" to opId, "authorized" to authorized),
                )
            },
            dispatch = ::runAuthorized,
            cancelScheduled = main::removeCallbacks,
            onComplete = { op -> if (op.authenticated && backgrounded) queueCleanup() },
        )
    private val seedWorker =
        SeedWorker(
            decrypt = { authorized, ciphertext ->
                VaultCipher.completeAuthorized(authorized as Cipher, ciphertext)
            },
            native = native,
            clock = SystemClock::elapsedRealtime,
            failureMessage = ::seedFailure,
        )

    init {
        channel.setMethodCallHandler(this)
        // Native readiness is established before any authentication or decrypt.
        worker.execute { nativeReady = probeNative() }
    }

    private fun probeNative(): Boolean =
        try {
            native.abiVersion() == BuildConfig.EXPECTED_NATIVE_ABI
        } catch (_: Throwable) {
            false
        }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val opId = arguments?.get("opId") as? Int
        if (call.method == "vaultOperationState") {
            val recoveryId = arguments?.get("recoveryId") as? Int
            if (recoveryId != null) gate.recoverReply(recoveryId, opId, ::clearAfterVaultWork)
            result.success(gate.state())
            return
        }
        val op = gate.reserve(call.method, opId, ChannelReply(result))
        if (op == null) {
            result.error("BUSY", "Finish or cancel the Android authentication first.", null)
            return
        }
        worker.execute {
            try {
                if (op.admissible(SystemClock.elapsedRealtime())) handle(op, call)
                else finish(op, Outcome.Interrupted)
            } catch (error: Throwable) {
                finish(op, failure(error))
            }
        }
    }

    private fun handle(op: Operation, call: MethodCall) {
        when (call.method) {
            "selfTestApplicationId" -> selfTestApplicationId(op)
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
            "status" -> status(op)
            "generate" -> generate(op, call)
            "inspectPhrase" ->
                succeed(op, material.inspect(call.argument<String>("mnemonic") ?: ""))
            "checkBackupWord" -> checkBackupWord(op, call)
            "restartBackupCheck" -> restartBackupCheck(op)
            "skipBackupCheckForDebug" -> skipBackupCheck(op)
            "openSecuritySettings", "openQuickSettings" ->
                main.post {
                    val outcome =
                        try {
                            val action = if (call.method == "openQuickSettings") {
                                Settings.ACTION_AIRPLANE_MODE_SETTINGS
                            } else {
                                Settings.ACTION_SECURITY_SETTINGS
                            }
                            activity.startActivity(Intent(action))
                            Outcome.Success(null)
                        } catch (e: Exception) {
                            failure(e)
                        }
                    gate.complete(op, outcome)
                }
            "prepareImport" -> prepareImport(op, call)
            "confirmBackup" -> confirmBackup(op, call)
            "discardDraft" -> {
                drafts.clearDraft()
                succeed(op, null)
            }
            "save" -> save(op)
            "sealViewKeys" -> sealViewKeys(op)
            "prepareViewKeys" -> prepareViewKeys(op, call)
            "unlock" -> unlock(op, call)
            "erase" -> erase(op, call)
            "finishErase" -> {
                eraseCoordinator.resume()
                succeed(op, null)
            }
            "practiceBackup" -> practiceBackup(op, call)
            "exportAccount",
            "signBatch" -> exportOrSign(op, call)
            else -> finish(op, Outcome.NotImplemented)
        }
    }

    private fun selfTestApplicationId(op: Operation) {
        userCheck(
            BuildConfig.BUILD_TYPE == "debug" &&
                BuildConfig.DEBUG &&
                activity.packageName == "org.zcash.airgap.airgapped_zcash_signer.vault_test"
        ) {
            "Vault authentication tests require the isolated debug application."
        }
        succeed(op, activity.packageName)
    }

    private fun status(op: Operation) {
        try {
            eraseCoordinator.resume()
        } catch (e: Exception) {
            succeed(
                op,
                mapOf(
                    "hasSigner" to file.hasCommittedData(),
                    "ready" to false,
                    "erasePending" to eraseCoordinator.isPending(),
                    "error" to
                        if (e is ErasePending) ErasePending.MESSAGE else VaultMessages.safe(e),
                ),
            )
            return
        }
        val exists = file.hasCommittedData()
        val screenLock = activity.getSystemService(KeyguardManager::class.java).isDeviceSecure
        try {
            requireDeviceLock()
            val info =
                if (exists || store.containsAlias(ALIAS)) keyInfo(key(create = false))
                else probeProtection()
            verifyKey(info)
            succeed(
                op,
                mapOf(
                    "hasSigner" to exists,
                    "ready" to true,
                    "protection" to protection(info),
                    "changeDetection" to
                        (exists && viewKeyPrecheck() is ViewKeyPrecheck.State.Ready),
                    "backupChecked" to (exists && metadata.getBoolean("backupChecked", false)),
                    "version" to BuildConfig.VERSION_NAME,
                    "screenLock" to screenLock,
                    "introSeen" to preferences.getBoolean("introSeen", false),
                    "internetPermission" to
                        (activity.checkSelfPermission(android.Manifest.permission.INTERNET) ==
                            PackageManager.PERMISSION_GRANTED),
                ),
            )
        } catch (e: Exception) {
            succeed(
                op,
                mapOf(
                    "hasSigner" to exists,
                    "ready" to false,
                    "protection" to "unavailable",
                    "error" to VaultMessages.safe(e),
                    "backupChecked" to (exists && metadata.getBoolean("backupChecked", false)),
                    "version" to BuildConfig.VERSION_NAME,
                    "screenLock" to screenLock,
                    "introSeen" to preferences.getBoolean("introSeen", false),
                    "internetPermission" to
                        (activity.checkSelfPermission(android.Manifest.permission.INTERNET) ==
                            PackageManager.PERMISSION_GRANTED),
                ),
            )
        }
    }

    private fun generate(op: Operation, call: MethodCall) {
        requireEmptyVault()
        requireDeviceLock()
        val protection = vaultKeyProtection()
        drafts.clearDraft()
        val entropy = createEntropy()
        try {
            check(entropy.size == 32)
            val words = material.mnemonic(entropy)
            val challenge = material.challenge(words.size)
            val questions = material.questions(entropy, challenge)
            val payload = material.pack(entropy, call.argument<String>("passphrase") ?: "")
            drafts.draft = Draft(DraftKind.GENERATED, payload, challenge)
            succeed(
                op,
                mapOf(
                    "words" to words,
                    "challenge" to challenge,
                    "questions" to questions,
                    "protection" to protection,
                ),
            )
        } finally {
            entropy.fill(0)
        }
    }

    private fun checkBackupWord(op: Operation, call: MethodCall) {
        val current =
            drafts.draft ?: throw VaultUserError("Your backup check expired. Start again.")
        val index = call.argument<Int>("question") ?: -1
        userRequire(index == current.verifiedAnswers && index in current.challenge.indices) {
            "Answer the current backup question."
        }
        val entropy = material.unpackEntropy(current.payload)
        try {
            val word = call.argument<String>("word")
            val correct = word == material.mnemonic(entropy)[current.challenge[index]]
            val complete = correct && index + 1 == SeedMaterial.QUESTION_COUNT
            if (complete && current.kind == DraftKind.PRACTICE) {
                userCheck(metadata.edit().putBoolean("backupChecked", true).commit()) {
                    "Could not record your backup check."
                }
                drafts.clearDraft()
            } else if (correct) {
                current.verifiedAnswers++
            }
            succeed(op, mapOf("correct" to correct, "complete" to complete))
        } finally {
            entropy.fill(0)
        }
    }

    private fun generatedDraft(): Draft =
        drafts.draft?.takeIf { it.kind == DraftKind.GENERATED }
            ?: throw VaultUserError("Generate your recovery phrase first.")

    private fun restartBackupCheck(op: Operation) {
        val current = generatedDraft()
        current.verifiedAnswers = 0
        current.debugSkipped = false
        succeed(op, null)
    }

    private fun skipBackupCheck(op: Operation) {
        BackupPolicy.requireDebugSkipAllowed(BuildConfig.BUILD_TYPE, BuildConfig.DEBUG)
        requireEmptyVault()
        generatedDraft().debugSkipped = true
        succeed(op, null)
    }

    private fun prepareImport(op: Operation, call: MethodCall) {
        requireEmptyVault()
        drafts.clearDraft()
        val entropy = material.entropy(call.argument<String>("mnemonic") ?: "")
        try {
            requireDeviceLock()
            val payload = material.pack(entropy, call.argument<String>("passphrase") ?: "")
            try {
                val protection = vaultKeyProtection()
                drafts.draft = Draft(DraftKind.IMPORTED, payload)
                succeed(op, mapOf("protection" to protection))
            } finally {
                if (drafts.draft?.payload !== payload) payload.fill(0)
            }
        } finally {
            entropy.fill(0)
        }
    }

    private fun confirmBackup(op: Operation, call: MethodCall) {
        val current = generatedDraft()
        val answers = call.argument<List<*>>("answers") ?: emptyList<Any>()
        val entropy = material.unpackEntropy(current.payload)
        try {
            val words = material.mnemonic(entropy)
            val confirmed =
                answers.size == current.challenge.size &&
                    current.challenge.indices.all { index ->
                        val answer = answers[index] as? String
                        answer != null &&
                            answer.length <= 32 &&
                            answer.trim().lowercase(java.util.Locale.ROOT) ==
                                words[current.challenge[index]]
                    }
            current.verifiedAnswers = if (confirmed) SeedMaterial.QUESTION_COUNT else 0
            userRequire(confirmed) {
                "Those words do not match. Check your written backup and try again."
            }
            succeed(op, null)
        } finally {
            entropy.fill(0)
        }
    }

    private fun save(op: Operation) {
        requireEmptyVault()
        val current =
            drafts.draft ?: throw VaultUserError("Your setup session expired. Start again.")
        userCheck(current.kind != DraftKind.PRACTICE) { "Your setup session expired. Start again." }
        BackupPolicy.requireCanSave(
            current.readyToSave,
            current.debugSkipped,
            BuildConfig.BUILD_TYPE,
            BuildConfig.DEBUG,
        )
        requireDeviceLock()
        val key = key(create = true)
        val info = keyInfo(key)
        verifyKey(info)
        val protection = protection(info)
        // Change detection is optional: a device that cannot make the
        // second key still saves the signer, with detection off.
        val viewKeyReady =
            try {
                deleteViewKeys() // Leftovers of an earlier signer.
                verifyKey(keyInfo(viewKey(create = true)))
                true
            } catch (_: Exception) {
                false
            }
        val cipher = VaultCipher.encrypt(key)
        authenticate(op, cipher, "Protect your signer") { authorized ->
            requireEmptyVault()
            userCheck(drafts.draft === current) { "Setup expired." }
            val payload = current.payload
            val encrypted = VaultCipher.completeAuthorized(authorized, payload)
            val envelope = VaultEnvelope.encode(authorized.iv, encrypted)
            // A failed metadata write must leave save retryable. Status ignores metadata
            // for a vault that did not commit.
            userCheck(
                metadata.edit().putBoolean("backupChecked", current.answersVerified).commit()
            ) {
                "Could not record setup details. Try again."
            }
            writeAtomically(file, envelope)
            // The vault is committed; deriving the viewing keys may fail
            // without undoing it. The native zeroes the payload.
            val derived =
                if (viewKeyReady && nativeReady) {
                    try {
                        NativeResults.viewKeys(native.deriveViewKeys(payload, 0))
                    } catch (_: Throwable) {
                        null
                    }
                } else null
            drafts.clearDraft()
            drafts.pendingViewKeys = derived
            mapOf(
                "changeDetection" to if (derived != null) "pending" else "unavailable",
                "protection" to protection,
            )
        }
    }

    private fun sealViewKeys(op: Operation) {
        // The second step of setup or repair: one prompt authorizes one
        // encryption of the pending keys under the viewing key.
        eraseCoordinator.requireNoPendingErase()
        userCheck(drafts.pendingViewKeys != null) { SEAL_EXPIRED }
        userCheck(file.hasCommittedData()) { "No signer is stored on this device." }
        requireDeviceLock()
        if (viewKeyPrecheck() is ViewKeyPrecheck.State.Damaged) deleteViewKeys()
        val key = viewKey(create = true)
        verifyKey(keyInfo(key))
        authenticate(op, VaultCipher.sealViewKeys(key), "Turn on change detection") { authorized ->
            val keys = drafts.pendingViewKeys ?: throw VaultUserError(SEAL_EXPIRED)
            try {
                val encrypted =
                    VaultCipher.completeAuthorized(authorized, keys, ViewKeyEnvelope.aad)
                writeAtomically(viewFile, ViewKeyEnvelope.encode(authorized.iv, encrypted))
                // Label reviews in this session too, without another unlock.
                if (nativeReady)
                    try {
                        native.loadViewKeys(keys)
                    } catch (_: Throwable) {}
            } finally {
                keys.fill(0)
                drafts.pendingViewKeys = null
            }
            null
        }
    }

    private fun prepareViewKeys(op: Operation, call: MethodCall) {
        // Repair, first step: decrypt the vault (like export) and derive
        // the viewing keys. They wait in Kotlin for "sealViewKeys".
        userCheck(nativeReady && probeNative()) { NativeErrors.NOT_READY }
        val checked = precheck()
        val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
        val job = SeedJob.DeriveViewKeys { keys ->
            drafts.pendingViewKeys?.fill(0)
            drafts.pendingViewKeys = keys
        }
        op.authorizedWork.set { authorized ->
            seedWorker.run(op, authorized, checked.ciphertext, job)
        }
        prompt(op, cipher, "Turn on change detection")
    }

    private fun unlock(op: Operation, call: MethodCall) {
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
        val viewCipher =
            (view as? ViewKeyPrecheck.State.Ready)?.let {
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
                val keys =
                    try {
                        VaultCipher.completeAuthorized(
                            authorized,
                            view.ciphertext,
                            ViewKeyEnvelope.aad,
                        )
                    } catch (_: AEADBadTagException) {
                        deleteViewKeys()
                        throw VaultUserError(VIEW_KEYS_DAMAGED)
                    } catch (_: Exception) {
                        // Fail this unlock once; the next takes the proof path.
                        deleteViewKeys()
                        throw VaultUserError(NativeErrors.message(NativeErrors.VIEWKEYS))
                    }
                try {
                    if (!op.admissible(SystemClock.elapsedRealtime())) return@authenticate null
                    native.loadViewKeys(keys)
                } catch (error: Throwable) {
                    val code = NativeErrors.code(error)
                    if (code == NativeErrors.VIEWKEYS) deleteViewKeys() else clearViewKeySession()
                    throw VaultUserError(NativeErrors.message(code))
                } finally {
                    keys.fill(0)
                }
                mapOf("changeDetection" to true)
            }
        } else {
            authenticate(
                op,
                VaultCipher.forPrompt(call.method, checked.key, checked.iv),
                "Unlock your signer",
            ) { authorized ->
                VaultCipher.completeAuthProof(authorized)
                mapOf("changeDetection" to false)
            }
        }
    }

    private fun erase(op: Operation, call: MethodCall) {
        userRequire(call.argument<String>("confirmation") == "erase") { "Type erase to confirm." }
        if (eraseCoordinator.resume()) {
            succeed(op, null)
            return
        }
        val checked = precheck()
        val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
        authenticate(op, cipher, "Erase this signer") { authorized ->
            VaultCipher.completeAuthProof(authorized)
            eraseCoordinator.beginAuthorized()
            null
        }
    }

    private fun deleteKey(alias: String) {
        val keyStore = store
        keyStore.deleteEntry(alias)
        check(!keyStore.containsAlias(alias))
    }

    private fun deleteVaultFile(target: AtomicFile) {
        target.delete()
        target.baseFile.requireNoVaultArtifacts()
    }

    private fun practiceBackup(op: Operation, call: MethodCall) {
        val checked = precheck()
        val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
        authenticate(op, cipher, "Check your paper backup") { authorized ->
            val plaintext = VaultCipher.completeAuthorized(authorized, checked.ciphertext)
            try {
                drafts.clearDraft()
                val entropy = material.unpackEntropy(plaintext)
                try {
                    val challenge = material.challenge(entropy.size * 3 / 4)
                    val questions = material.questions(entropy, challenge)
                    drafts.draft = Draft(DraftKind.PRACTICE, material.pack(entropy, ""), challenge)
                    mapOf("questions" to questions)
                } finally {
                    entropy.fill(0)
                }
            } finally {
                plaintext.fill(0)
            }
        }
    }

    private fun exportOrSign(op: Operation, call: MethodCall) {
        // Readiness first: no prompt if the signing component cannot run.
        userCheck(nativeReady && probeNative()) { NativeErrors.NOT_READY }
        val request = if (call.method == "signBatch") signRequest(call) else null
        val checked = precheck()
        val cipher = VaultCipher.forPrompt(call.method, checked.key, checked.iv)
        val title = if (request == null) "Export viewing key" else "Sign this request"
        val job = if (request == null) SeedJob.Export else SeedJob.Sign(request)
        op.authorizedWork.set { authorized ->
            seedWorker.run(op, authorized, checked.ciphertext, job)
        }
        prompt(op, cipher, title)
    }

    /** Validates the non-secret signing request before any prompt. */
    private fun signRequest(call: MethodCall): SignRequest {
        val cbor = call.argument<ByteArray>("cbor") ?: throw VaultUserError(INVALID_REQUEST)
        userRequire(cbor.size in 1..MAX_BATCH_CBOR_BYTES) { INVALID_REQUEST }
        val digest = digestBytes(call, "requestDigest")
        val actual = java.security.MessageDigest.getInstance("SHA-256").digest(cbor)
        userRequire(java.security.MessageDigest.isEqual(digest, actual)) { INVALID_REQUEST }
        return SignRequest(cbor, digest, digestBytes(call, "reviewDigest"))
    }

    private fun digestBytes(call: MethodCall, field: String): ByteArray {
        val hex = call.argument<String>(field) ?: throw VaultUserError(INVALID_REQUEST)
        userRequire(hex.length == 64 && DIGEST_HEX.matches(hex)) { INVALID_REQUEST }
        return ByteArray(32) { index ->
            ((hex[index * 2].digitToInt(16) shl 4) or hex[index * 2 + 1].digitToInt(16)).toByte()
        }
    }

    private fun viewKeyPrecheck(): ViewKeyPrecheck.State<SecretKey> =
        ViewKeyPrecheck.run(
            exists = { viewFile.hasCommittedData() },
            length = { viewFile.committedLength() },
            readFully = { viewFile.readBounded(ViewKeyEnvelope.FILE_BYTES) },
            verifiedKey = {
                (store.getKey(VIEW_ALIAS, null) as? SecretKey)?.also { verifyKey(keyInfo(it)) }
            },
        )

    /**
     * Turns change detection off: the file, its key and the session keys. Repair (or the next
     * setup) creates fresh ones.
     */
    private fun deleteViewKeys() {
        try {
            viewFile.delete()
        } catch (_: Exception) {}
        try {
            store.deleteEntry(VIEW_ALIAS)
        } catch (_: Exception) {}
        clearViewKeySession()
    }

    private fun clearViewKeySession() {
        if (nativeReady)
            try {
                native.clearViewKeys()
            } catch (_: Throwable) {}
    }

    private fun writeAtomically(target: AtomicFile, bytes: ByteArray) {
        val stream = target.startWrite()
        try {
            stream.write(bytes)
            stream.fd.sync()
            target.finishWrite(stream)
        } catch (error: Exception) {
            target.failWrite(stream)
            throw error
        }
        // Android's AtomicFile can log a failed rename without throwing.
        check(target.readBounded(bytes.size).contentEquals(bytes))
    }

    private fun precheck(): VaultPrecheck.Checked<SecretKey> =
        VaultPrecheck.run(
            exists = {
                eraseCoordinator.requireNoPendingErase()
                file.hasCommittedData()
            },
            requireDeviceLock = ::requireDeviceLock,
            verifiedKey = { key(create = false).also { verifyKey(keyInfo(it)) } },
            length = { file.committedLength() },
            readFully = { file.readBounded(VaultPrecheck.MAX_VAULT_BYTES.toInt()) },
        )

    private fun requireEmptyVault() {
        eraseCoordinator.requireNoPendingErase()
        userCheck(!file.hasCommittedData()) {
            "A signer already exists. It will not be overwritten."
        }
    }

    private fun requireDeviceLock() {
        userCheck(activity.getSystemService(KeyguardManager::class.java).isDeviceSecure) {
            "Set a device PIN, password, or pattern in Android Settings before continuing."
        }
    }

    private fun vaultKeyProtection(): String {
        val info = keyInfo(key(create = true))
        verifyKey(info)
        return protection(info)
    }

    private fun probeProtection(): KeyInfo {
        try {
            return keyInfo(key(PROBE_ALIAS, mayCreate = true) { "Seed protection is unavailable." })
        } finally {
            store.deleteEntry(PROBE_ALIAS)
        }
    }

    /** The vault key. It is never created while a vault file exists. */
    private fun key(create: Boolean): SecretKey =
        key(ALIAS, create && !file.hasCommittedData()) {
            "The signer encryption key is unavailable. Restore from your offline backup."
        }

    /** The viewing-key file's key, with the same protection as the vault key. */
    private fun viewKey(create: Boolean): SecretKey =
        key(VIEW_ALIAS, create && !viewFile.hasCommittedData()) {
            "Change detection is off on this phone."
        }

    private fun key(alias: String, mayCreate: Boolean, unavailable: () -> String): SecretKey {
        (store.getKey(alias, null) as? SecretKey)?.let {
            return it
        }
        userCheck(mayCreate, unavailable)
        fun generate(strongBox: Boolean): SecretKey {
            val spec =
                KeyGenParameterSpec.Builder(
                        alias,
                        KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                    )
                    .setKeySize(256)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setRandomizedEncryptionRequired(true)
                    .setUserAuthenticationRequired(true)
                    .setUserAuthenticationParameters(
                        0,
                        KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL,
                    )
                    .setIsStrongBoxBacked(strongBox)
            // Android 12–14 have documented unlocked-device-key bugs. Authentication still
            // applies on those releases; add the extra lock-state constraint on Android 15+.
            if (Build.VERSION.SDK_INT >= 35) spec.setUnlockedDeviceRequired(true)
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
                .run {
                    init(spec.build())
                    generateKey()
                }
        }
        val key =
            if (
                activity.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
            ) {
                try {
                    generate(true)
                } catch (_: StrongBoxUnavailableException) {
                    generate(false)
                }
            } else generate(false)
        try {
            verifyKey(keyInfo(key))
        } catch (e: Exception) {
            store.deleteEntry(alias)
            throw e
        }
        return key
    }

    private fun keyInfo(key: SecretKey): KeyInfo =
        SecretKeyFactory.getInstance(key.algorithm, "AndroidKeyStore")
            .getKeySpec(key, KeyInfo::class.java) as KeyInfo

    @Suppress("DEPRECATION")
    private fun verifyKey(info: KeyInfo) {
        val hardware =
            if (Build.VERSION.SDK_INT >= 31) {
                info.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX ||
                    info.securityLevel == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT
            } else info.isInsideSecureHardware
        userCheck(
            hardware &&
                info.keySize == 256 &&
                info.isUserAuthenticationRequired &&
                info.userAuthenticationType ==
                    (KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL) &&
                info.isUserAuthenticationRequirementEnforcedBySecureHardware &&
                info.userAuthenticationValidityDurationSeconds <= 0
        ) {
            "This device cannot provide authenticated hardware-backed seed protection."
        }
    }

    private fun protection(info: KeyInfo): String =
        if (
            Build.VERSION.SDK_INT >= 31 &&
                info.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX
        )
            "strongbox"
        else "tee"

    /** Shows the system prompt for a method other than export or signing. */
    private fun authenticate(op: Operation, cipher: Cipher, title: String, work: (Cipher) -> Any?) {
        op.authorizedWork.set { authorized -> Outcome.Success(work(authorized as Cipher)) }
        prompt(op, cipher, title)
    }

    /**
     * The prompt's cancellation signal and callback belong to [op]: a callback for an operation
     * that is no longer current does nothing, so a late error from an old prompt can never affect a
     * newer one.
     */
    private fun prompt(op: Operation, cipher: Cipher, title: String) = main.post {
        val signal = CancellationSignal()
        if (!gate.beginPrompt(op, Cancellable { signal.cancel() })) {
            op.authorizedWork.set(null)
            if (backgrounded) queueCleanup()
            return@post
        }
        try {
            BiometricPrompt.Builder(activity)
                .setTitle(title)
                .setSubtitle("Use your fingerprint or device screen lock")
                .setAllowedAuthenticators(
                    BiometricManager.Authenticators.BIOMETRIC_STRONG or
                        BiometricManager.Authenticators.DEVICE_CREDENTIAL
                )
                .setConfirmationRequired(true)
                .build()
                .authenticate(
                    BiometricPrompt.CryptoObject(cipher),
                    signal,
                    activity.mainExecutor,
                    object : BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(
                            auth: BiometricPrompt.AuthenticationResult
                        ) {
                            if (gate.current !== op) return
                            val authorized = auth.cryptoObject?.cipher
                            if (authorized == null) {
                                gate.complete(
                                    op,
                                    Outcome.Failure(
                                        "VAULT_ERROR",
                                        "Authentication did not authorize the vault.",
                                    ),
                                )
                                return
                            }
                            gate.authenticationSucceeded(
                                op,
                                authorized,
                                auth.authenticationType ==
                                    BiometricPrompt.AUTHENTICATION_RESULT_TYPE_DEVICE_CREDENTIAL,
                            )
                        }

                        override fun onAuthenticationError(code: Int, message: CharSequence) {
                            if (gate.current !== op) return
                            if (backgrounded) queueCleanup()
                            // Never include raw platform/crypto exceptions or secret arguments.
                            gate.authenticationError(op)
                        }
                    },
                )
        } catch (error: Throwable) {
            gate.complete(op, failure(error))
        }
    }

    /** Called by the gate (main thread) once the operation may use its authorization. */
    private fun runAuthorized(op: Operation, authorized: Any) {
        worker.execute {
            val work = op.authorizedWork.getAndSet(null)
            val outcome =
                try {
                    if (!op.valid.get()) Outcome.Interrupted
                    else work?.invoke(authorized) ?: Outcome.Interrupted
                } catch (error: Throwable) {
                    failure(error)
                }
            finish(op, outcome)
            if (backgrounded) clearViewKeySession()
        }
    }

    private fun succeed(op: Operation, value: Any?) = finish(op, Outcome.Success(value))

    private fun finish(op: Operation, outcome: Outcome) {
        main.post {
            op.authorizedWork.set(null)
            gate.complete(op, outcome)
        }
    }

    private fun failure(error: Throwable) =
        if (error is ErasePending) Outcome.Failure("ERASE_PENDING", ErasePending.MESSAGE)
        else Outcome.Failure("VAULT_ERROR", VaultMessages.safe(error))

    /** Runs on the worker. */
    private fun seedFailure(error: Throwable): String =
        if (error is IllegalStateException && error.message?.startsWith("E_") == true) {
            val code = NativeErrors.code(error)
            // The labels shown were not this signer's: never use these keys again.
            if (code == NativeErrors.REVIEW) deleteViewKeys()
            NativeErrors.message(code)
        } else VaultMessages.safe(error)

    fun onBackground() {
        backgrounded = true
        // A device-credential prompt can stop the Activity; preserve only its in-flight
        // operation. Otherwise abandon uncommitted setup material when leaving the app.
        val preserveDraft = gate.prompting
        gate.background()
        if (!preserveDraft) queueCleanup()
    }

    fun onForeground(activity: Any) {
        backgrounded = false
        gate.foreground(activity)
    }

    private fun queueCleanup() {
        if (worker.isShutdown || !cleanupQueued.compareAndSet(false, true)) return
        worker.execute {
            cleanupQueued.set(false)
            drafts.clearDraft()
            clearViewKeySession()
        }
    }

    private fun clearAfterVaultWork(complete: (Boolean) -> Unit) {
        // The worker also loads view keys. Clear behind it even if the old reply already left.
        worker.execute {
            drafts.clearDraft()
            val cleared =
                try {
                    if (nativeReady) native.clearViewKeys()
                    true
                } catch (_: Throwable) {
                    false
                }
            main.post { complete(cleared) }
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        gate.close()
        queueCleanup()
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
        private const val PROBE_ALIAS = "zigner.probe.aes256.v1"
        private const val VIEW_ALIAS = "zigner.view-keys.aes256.v1"
        const val SEAL_EXPIRED =
            "This step expired. You can turn on change detection later from a review."
        const val VIEW_KEYS_DAMAGED =
            "Change detection data failed its integrity check and was removed. Unlock again."
        private const val MAX_BATCH_CBOR_BYTES = 80 * 1024
        private const val INVALID_REQUEST = "This signing request could not be read. Scan it again."
        private val DIGEST_HEX = Regex("^[0-9a-f]{64}$")
    }
}
