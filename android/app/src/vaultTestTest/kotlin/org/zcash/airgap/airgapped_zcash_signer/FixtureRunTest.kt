package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.*
import org.junit.Test

class FixtureRunTest {
    private class Storage {
        var request: String? = "start $ID"
        var record: String? = null
        var digest: String? = null
        var writes = 0
        var deletions = 0

        fun run() =
            FixtureRun(
                request = { request },
                record = { record },
                persist = {
                    writes++
                    record = it
                },
                emptyVault = { digest == null },
                vaultDigest = { digest },
                deleteViewFile = {
                    deletions++
                    true
                },
            )
    }

    @Test
    fun absenceOfRunRequestOrFreshVaultCannotAuthorizeMutation() {
        val storage = Storage().apply { digest = "unrelated" }
        for (request in listOf(null, "start", "start $ID", "restart $ID")) {
            storage.request = request
            assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        }
        assertEquals(0, storage.writes)
        assertEquals(0, storage.deletions)
    }

    @Test
    fun abandonedStartWrongRunIdAndReplacedVaultFailBeforeDeletion() {
        val storage = Storage()
        val start = storage.run()
        assertEquals("start", start.begin())
        storage.digest = "original"
        storage.request = "restart $ID"
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        start.completeStart()
        storage.request = "restart ${"b".repeat(32)}"
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        storage.request = "restart $ID"
        storage.digest = "replacement"
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        assertEquals(0, storage.deletions)
    }

    @Test
    fun matchingRestartCanDropOnceAndRechecksFixtureIdentityBeforeDeleting() {
        val storage = Storage()
        val start = storage.run()
        start.begin()
        storage.digest = "original"
        start.completeStart()
        storage.request = "restart $ID"
        val restart = storage.run()
        assertEquals("restart", restart.begin())
        storage.digest = "replacement"
        assertThrows(IllegalStateException::class.java) { restart.dropViewFile() }
        assertEquals(0, storage.deletions)
        storage.digest = "original"
        assertTrue(restart.dropViewFile())
        assertThrows(IllegalStateException::class.java) { restart.dropViewFile() }
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        assertEquals(1, storage.deletions)
    }

    @Test
    fun retryRequiresTheSameVaultFromAnInterruptedVerifiedRestart() {
        val storage = Storage()
        val start = storage.run()
        start.begin()
        storage.digest = "original"
        start.completeStart()
        storage.request = "retry $ID"
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        storage.request = "restart $ID"
        val restart = storage.run()
        restart.begin()
        assertTrue(restart.dropViewFile())
        storage.request = "retry ${"b".repeat(32)}"
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        storage.request = "retry $ID"
        storage.digest = "replacement"
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        assertEquals(1, storage.deletions)
        storage.digest = "original"
        val retry = storage.run()
        assertEquals("retry", retry.begin())
        assertTrue(retry.dropViewFile())
        assertThrows(IllegalStateException::class.java) { storage.run().begin() }
        assertEquals(2, storage.deletions)
    }

    companion object {
        private val ID = "a".repeat(32)
    }
}
