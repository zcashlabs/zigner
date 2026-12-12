package org.zcash.airgap.airgapped_zcash_signer

/** The runner selects the phase explicitly. A restart also binds the exact committed vault. */
internal class FixtureRun(
    private val request: () -> String?,
    private val record: () -> String?,
    private val persist: (String) -> Unit,
    private val emptyVault: () -> Boolean,
    private val vaultDigest: () -> String?,
    private val deleteViewFile: () -> Boolean,
) {
    private var active: String? = null
    private var id: String? = null
    private var restart: Pair<String, String>? = null

    fun begin(): String {
        check(active == null)
        val match =
            request()?.trim()?.let { REQUEST.matchEntire(it) } ?: error("Missing run request")
        val (phase, runId) = match.destructured
        when (phase) {
            "start" -> {
                check(record() == null && emptyVault())
                persist("started $runId")
            }
            "restart",
            "retry" -> {
                val persisted = checkNotNull(record())
                val prefix = if (phase == "restart") "ready $runId " else "restarting $runId "
                check(persisted.startsWith(prefix))
                val digest = checkNotNull(vaultDigest())
                check(persisted == "$prefix$digest")
                val next = if (phase == "restart") "restarting" else "retrying"
                val nextRecord = "$next $runId $digest"
                persist(nextRecord)
                restart = nextRecord to digest
            }
            else -> error("Invalid fixture phase")
        }
        id = runId
        active = phase
        return phase
    }

    fun completeStart() {
        val runId = checkNotNull(id)
        check(active == "start" && record() == "started $runId")
        persist("ready $runId ${checkNotNull(vaultDigest())}")
        active = null
    }

    fun dropViewFile(): Boolean {
        val (expectedRecord, digest) = checkNotNull(restart)
        check(record() == expectedRecord)
        check(vaultDigest() == digest)
        restart = null
        return deleteViewFile()
    }

    companion object {
        private val REQUEST = Regex("(start|restart|retry) ([a-f0-9]{32})")
    }
}
