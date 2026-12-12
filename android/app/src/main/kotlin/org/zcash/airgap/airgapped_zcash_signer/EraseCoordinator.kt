package org.zcash.airgap.airgapped_zcash_signer

internal class ErasePending : RuntimeException(MESSAGE) {
    companion object {
        const val MESSAGE = "Erase was authorized. Finish removing the signer to continue."
    }
}

/** Owns the durable intent and idempotent cleanup sequence. Call on the vault worker. */
internal class EraseCoordinator(
    private val markerExists: () -> Boolean,
    private val persistMarker: () -> Unit,
    private val verifyMarker: () -> Unit,
    private val removeMarker: () -> Unit,
    private val deleteArtifacts: List<() -> Unit>,
    private val clearMetadata: () -> Unit,
) {
    fun isPending() = markerExists()

    fun requireNoPendingErase() {
        if (isPending()) throw ErasePending()
    }

    fun beginAuthorized() {
        requireNoPendingErase()
        try {
            persistMarker()
            check(isPending())
        } catch (error: Exception) {
            if (isPending()) throw ErasePending()
            throw error
        }
        resume()
    }

    fun resume(): Boolean {
        if (!isPending()) return false
        try {
            verifyMarker()
            EraseSteps.run(*deleteArtifacts.toTypedArray()) {
                clearMetadata()
                removeMarker()
                check(!isPending())
            }
        } catch (_: Exception) {
            throw ErasePending()
        }
        return true
    }
}
