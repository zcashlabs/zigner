package org.zcash.airgap.airgapped_zcash_signer

internal enum class DraftKind {
    GENERATED,
    IMPORTED,
    PRACTICE,
}

internal class Draft(
    val kind: DraftKind,
    val payload: ByteArray,
    val challenge: List<Int> = emptyList(),
) {
    var verifiedAnswers = 0
    var debugSkipped = false
    val answersVerified
        get() = verifiedAnswers == SeedMaterial.QUESTION_COUNT

    val readyToSave
        get() = kind == DraftKind.IMPORTED || answersVerified
}

/** Uncommitted seed material and viewing keys. Owned by the vault worker. */
internal class VaultDrafts {
    var draft: Draft? = null
    var pendingViewKeys: ByteArray? = null

    fun clearDraft() {
        draft?.payload?.fill(0)
        draft = null
        pendingViewKeys?.fill(0)
        pendingViewKeys = null
    }
}
