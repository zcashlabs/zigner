package org.zcash.airgap.airgapped_zcash_signer

import java.security.MessageDigest
import java.security.SecureRandom
import java.text.Normalizer
import java.util.Collections
import java.util.Locale

/**
 * BIP-39 encoding with the reference English word list. No secret logging. The seed itself is
 * derived in Rust (`bip39_seed.rs`) from the packed vault payload, in buffers that are wiped.
 */
internal class SeedMaterial(private val words: List<String>) {
    init {
        require(words.size == WORD_COUNT && words.distinct().size == WORD_COUNT)
        require(words.all { it.length in 3..8 && it.all { char -> char in 'a'..'z' } })
    }

    private val indices = words.withIndex().associate { it.value to it.index }
    private val random = SecureRandom()

    fun challenge(wordCount: Int): List<Int> {
        require(wordCount in 12..24 && wordCount % 3 == 0)
        return (0 until wordCount).shuffled(random).take(QUESTION_COUNT).sorted()
    }

    fun mnemonic(entropy: ByteArray): List<String> {
        val indices = wordIndices(entropy)
        try {
            return indices.map { words[it] }
        } finally {
            indices.fill(0)
        }
    }

    private fun wordIndices(entropy: ByteArray): IntArray {
        require(validEntropySize(entropy.size))
        val hash = MessageDigest.getInstance("SHA-256").digest(entropy)
        try {
            val bitCount = entropy.size * 8
            return IntArray((bitCount + bitCount / 32) / 11) { word ->
                var index = 0
                for (offset in 0..10) {
                    val bit = word * 11 + offset
                    val value =
                        if (bit < bitCount) {
                            (entropy[bit / 8].toInt() ushr (7 - bit % 8)) and 1
                        } else {
                            (hash[0].toInt() ushr (7 - (bit - bitCount))) and 1
                        }
                    index = (index shl 1) or value
                }
                index
            }
        } finally {
            hash.fill(0)
        }
    }

    fun inspect(phrase: String): Map<String, Any> {
        val normalized = normalizePhrase(phrase)
        val tokens = splitWords(normalized)
        val prefix =
            tokens
                .lastOrNull()
                .orEmpty()
                .takeUnless {
                    normalized.lastOrNull()?.isWhitespace() == true
                }
                .orEmpty()
        val suggestions =
            if (prefix.isEmpty()) emptyList()
            else {
                words.asSequence().filter { it.startsWith(prefix) }.take(CHOICE_COUNT).toList()
            }
        val valid =
            try {
                entropy(tokens).fill(0)
                true
            } catch (_: VaultUserError) {
                false
            }
        return mapOf("count" to tokens.size, "valid" to valid, "suggestions" to suggestions)
    }

    private fun normalizePhrase(phrase: String): String {
        userRequire(phrase.length <= MAX_PHRASE_CHARS) { "Recovery phrase is too long." }
        return Normalizer.normalize(phrase, Normalizer.Form.NFKD).lowercase(Locale.ROOT)
    }

    private fun splitWords(normalized: String): List<String> {
        val trimmed = normalized.trim()
        return if (trimmed.isEmpty()) emptyList() else trimmed.split(WHITESPACE)
    }

    fun questions(entropy: ByteArray, challenge: List<Int>): List<Map<String, Any>> {
        val phrase = mnemonic(entropy)
        check(challenge.size == QUESTION_COUNT && challenge.distinct().size == QUESTION_COUNT)
        return challenge.map { index ->
            val correct = phrase[index]
            val correctIndex = checkNotNull(indices[correct])
            val distractors = linkedSetOf<Int>()
            // Sample five different indices in a fixed number of draws and leave out the answer.
            for (upper in (WORD_COUNT - CHOICE_COUNT + 1)..<WORD_COUNT) {
                val pick = random.nextInt(upper)
                if (!distractors.add(pick)) check(distractors.add(upper - 1))
            }
            val shuffled =
                distractors.mapTo(mutableListOf(correct)) { offset ->
                    words[if (offset < correctIndex) offset else offset + 1]
                }
            Collections.shuffle(shuffled, random)
            mapOf("index" to index, "choices" to shuffled)
        }
    }

    fun entropy(phrase: String): ByteArray = entropy(splitWords(normalizePhrase(phrase)))

    private fun entropy(tokens: List<String>): ByteArray {
        userRequire(tokens.size in 12..24 && tokens.size % 3 == 0) {
            "Enter 12, 15, 18, 21, or 24 recovery words."
        }
        val values = IntArray(tokens.size)
        val entropy = ByteArray(tokens.size * 4 / 3)
        try {
            for ((index, token) in tokens.withIndex()) {
                values[index] =
                    indices[token]
                        ?: throw VaultUserError(
                            "Use the English BIP-39 word list. Check each recovery word."
                        )
            }
            for (bit in 0 until entropy.size * 8) {
                val value = (values[bit / 11] ushr (10 - bit % 11)) and 1
                val byte = bit / 8
                entropy[byte] = (entropy[byte].toInt() or (value shl (7 - bit % 8))).toByte()
            }
            val expected = wordIndices(entropy)
            try {
                userRequire(values.contentEquals(expected)) {
                    "Recovery phrase checksum is invalid. Check the words and their order."
                }
            } finally {
                expected.fill(0)
            }
            return entropy
        } catch (error: Exception) {
            entropy.fill(0)
            throw error
        } finally {
            values.fill(0)
        }
    }

    // The vault encrypts entropy + optional NFKD BIP-39 passphrase, never a plaintext phrase file.
    fun pack(entropy: ByteArray, passphrase: String): ByteArray {
        require(validEntropySize(entropy.size))
        userRequire(passphrase.length <= MAX_PASSPHRASE_CHARS) {
            "Passphrase must be at most 256 characters."
        }
        val pass =
            Normalizer.normalize(passphrase, Normalizer.Form.NFKD).toByteArray(Charsets.UTF_8)
        return try {
            userRequire(pass.size <= MAX_PASSPHRASE_BYTES) {
                "The normalized passphrase is too long."
            }
            ByteArray(1 + entropy.size + pass.size).also {
                it[0] = entropy.size.toByte()
                entropy.copyInto(it, 1)
                pass.copyInto(it, 1 + entropy.size)
            }
        } finally {
            pass.fill(0)
        }
    }

    fun unpackEntropy(payload: ByteArray): ByteArray {
        val entropyBytes = payload.firstOrNull()?.toInt()?.and(255) ?: 0
        userRequire(
            validEntropySize(entropyBytes) &&
                payload.size in (1 + entropyBytes)..(1 + entropyBytes + MAX_PASSPHRASE_BYTES)
        ) {
            "Invalid signer data."
        }
        return payload.copyOfRange(1, 1 + entropyBytes)
    }

    private fun validEntropySize(bytes: Int) = bytes in 16..32 && bytes % 4 == 0

    companion object {
        const val QUESTION_COUNT = 3
        const val MAX_PHRASE_CHARS = 1024
        private val WHITESPACE = Regex("\\s+")
        private const val WORD_COUNT = 2048
        private const val CHOICE_COUNT = 6
        private const val MAX_PASSPHRASE_CHARS = 256
        private const val MAX_PASSPHRASE_BYTES = 1024
    }
}
