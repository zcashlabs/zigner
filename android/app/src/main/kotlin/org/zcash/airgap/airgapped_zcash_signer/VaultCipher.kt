package org.zcash.airgap.airgapped_zcash_signer

import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Initializing an auth-per-use cipher is allowed before the system prompt.
 * Sending AAD or payload bytes is a protected operation and must wait for its
 * authorized CryptoObject, including on StrongBox implementations.
 */
internal object VaultCipher {
    fun encrypt(key: SecretKey, cipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")): Cipher =
        cipher.apply { init(Cipher.ENCRYPT_MODE, key) }

    fun decrypt(key: SecretKey, iv: ByteArray, cipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")): Cipher =
        cipher.apply { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv)) }

    /** Methods whose prompt authorizes a decryption of the vault file. */
    val DECRYPTING = setOf("exportAccount", "signBatch", "practiceBackup")

    /**
     * Methods whose prompt only proves a fresh authorization of the vault key.
     * Unlock gates only the UI and erase deletes the key, so neither needs the
     * plaintext: the prompt authorizes an encryption of random bytes instead.
     */
    val PROOF_ONLY = setOf("unlock", "erase")

    /** The cipher a vault prompt authorizes for [method]. Proof-only methods never decrypt. */
    fun forPrompt(method: String, key: SecretKey, iv: ByteArray, cipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")): Cipher = when (method) {
        in PROOF_ONLY -> authProof(key, cipher)
        in DECRYPTING -> decrypt(key, iv, cipher)
        else -> throw IllegalArgumentException("No vault prompt for $method")
    }

    /** An encryption with the auth-per-use vault key, used only to prove authorization. */
    fun authProof(key: SecretKey, cipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")): Cipher =
        cipher.apply { init(Cipher.ENCRYPT_MODE, key) }

    /** Uses the authorized proof once on random bytes and discards the result. */
    fun completeAuthProof(cipher: Cipher) {
        val random = ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }
        completeAuthorized(cipher, random).fill(0)
    }

    /** Call only inside the successful BiometricPrompt CryptoObject callback. */
    fun completeAuthorized(cipher: Cipher, input: ByteArray): ByteArray {
        cipher.updateAAD(VaultEnvelope.aad)
        return cipher.doFinal(input)
    }
}
