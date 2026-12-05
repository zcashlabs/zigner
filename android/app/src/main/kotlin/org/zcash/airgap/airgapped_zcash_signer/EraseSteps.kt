package org.zcash.airgap.airgapped_zcash_signer

/**
 * Erasing runs every step in order, each on its own, so one failure cannot
 * skip the rest. It fails only if a required step failed: destroying the
 * vault key or deleting the vault file.
 */
internal object EraseSteps {
    class Step(val required: Boolean, val action: () -> Any?)

    fun run(steps: List<Step>) {
        var failed = false
        for (step in steps) {
            try { step.action() } catch (_: Throwable) { if (step.required) failed = true }
        }
        userCheck(!failed) { "Zigner could not finish erasing this signer. Try again." }
    }
}
