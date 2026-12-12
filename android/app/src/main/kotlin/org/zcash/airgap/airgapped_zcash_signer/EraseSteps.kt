package org.zcash.airgap.airgapped_zcash_signer

/** The authorized erase remains pending until every deletion has succeeded. */
internal object EraseSteps {
    fun run(vararg steps: () -> Unit, finish: () -> Unit) {
        var failed = false
        for (step in steps) {
            try {
                step()
            } catch (_: Exception) {
                failed = true
            }
        }
        userCheck(!failed) { "Zigner could not finish erasing this signer. Try again." }
        finish()
    }
}
