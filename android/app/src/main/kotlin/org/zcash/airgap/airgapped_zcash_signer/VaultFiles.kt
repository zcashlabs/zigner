package org.zcash.airgap.airgapped_zcash_signer

import android.util.AtomicFile
import java.io.File
import java.io.InputStream

// AtomicFile may restore its legacy backup over the base file on openRead.
private fun AtomicFile.legacyBackup() = File(baseFile.path + ".bak")

internal fun AtomicFile.hasCommittedData() = baseFile.exists() || legacyBackup().exists()

internal fun AtomicFile.committedLength(): Long {
    val backup = legacyBackup()
    return if (backup.exists()) backup.length() else baseFile.length()
}

internal fun AtomicFile.readBounded(maxBytes: Int) = openRead().use { readBounded(it, maxBytes) }

internal fun readBounded(stream: InputStream, maxBytes: Int): ByteArray {
    require(maxBytes in 1..VaultPrecheck.MAX_VAULT_BYTES)
    val bytes = ByteArray(maxBytes + 1)
    var bytesRead = 0
    while (bytesRead < bytes.size) {
        val count = stream.read(bytes, bytesRead, bytes.size - bytesRead)
        if (count < 0) break
        check(count > 0)
        bytesRead += count
    }
    userRequire(bytesRead <= maxBytes) { "Signer vault is damaged." }
    return bytes.copyOf(bytesRead)
}

internal fun File.requireNoVaultArtifacts() {
    check(!exists() && !File(path + ".bak").exists() && !File(path + ".new").exists())
}
