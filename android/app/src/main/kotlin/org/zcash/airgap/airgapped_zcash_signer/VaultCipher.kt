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

    /**
     * Unlock gates only the UI, so it never decrypts the vault: the prompt
     * authorizes an encryption with the same auth-per-use vault key instead.
     */
    fun unlockProof(key: SecretKey, cipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")): Cipher =
        cipher.apply { init(Cipher.ENCRYPT_MODE, key) }

    /** Uses the authorized unlock proof once on random bytes and discards the result. */
    fun completeUnlockProof(cipher: Cipher) {
        val random = ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }
        completeAuthorized(cipher, random).fill(0)
    }

    /** Call only inside the successful BiometricPrompt CryptoObject callback. */
    fun completeAuthorized(cipher: Cipher, input: ByteArray): ByteArray {
        cipher.updateAAD(VaultEnvelope.aad)
        return cipher.doFinal(input)
    }
}
