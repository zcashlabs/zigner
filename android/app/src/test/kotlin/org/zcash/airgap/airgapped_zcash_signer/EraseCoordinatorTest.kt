package org.zcash.airgap.airgapped_zcash_signer

import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class EraseCoordinatorTest {
    @get:Rule val folder = TemporaryFolder()

    private class Storage(directory: File) {
        val marker = File(directory, "erase")
        val vault = File(directory, "vault")
        val view = File(directory, "view")
        val aliases = mutableSetOf("vault", "view")
        val attempts = mutableListOf<String>()
        var checked = true
        var fail: String? = null

        init {
            vault.writeText("fixture vault")
            view.writeText("fixture view")
        }

        private fun step(name: String, write: () -> Unit) {
            attempts += name
            if (fail == name) error("Failed $name")
            write()
        }

        fun coordinator() =
            EraseCoordinator(
                markerExists = marker::exists,
                persistMarker = {
                    step("record") { marker.writeText("1") }
                    if (fail == "record verification") error("Failed after persisting")
                },
                verifyMarker = { check(marker.readText() == "1") },
                removeMarker = { step("remove marker") { marker.delete() } },
                deleteArtifacts =
                    listOf(
                        { step("delete vault key") { aliases.remove("vault") } },
                        { step("delete view key") { aliases.remove("view") } },
                        {
                            step("delete vault file") {
                                vault.delete()
                                vault.requireNoVaultArtifacts()
                            }
                        },
                        {
                            step("delete view file") {
                                view.delete()
                                view.requireNoVaultArtifacts()
                            }
                        },
                    ),
                clearMetadata = { step("metadata") { checked = false } },
            )
    }

    @Test
    fun failureBeforeMarkerCommitPreservesSignerAndLeavesNoRecoveryTask() {
        val storage = Storage(folder.newFolder())
        storage.fail = "record"
        assertThrows(IllegalStateException::class.java) { storage.coordinator().beginAuthorized() }
        val restarted = storage.coordinator()
        assertFalse(restarted.resume())
        assertTrue(storage.vault.exists())
        assertTrue(storage.view.exists())
        assertEquals(setOf("vault", "view"), storage.aliases)
        assertEquals(listOf("record"), storage.attempts)
    }

    @Test
    fun recoverEachFailureFromPersistedStateAndLeaveNewSignerAlone() {
        val boundaries =
            listOf(
                "record verification",
                "delete vault key",
                "delete view key",
                "delete vault file",
                "delete view file",
                "metadata",
                "remove marker",
            )
        for (boundary in boundaries) {
            val storage = Storage(folder.newFolder())
            storage.fail = boundary
            assertThrows(boundary, ErasePending::class.java) {
                storage.coordinator().beginAuthorized()
            }
            assertTrue(boundary, storage.marker.exists())
            assertThrows(boundary, ErasePending::class.java) {
                storage.coordinator().requireNoPendingErase()
            }
            if (boundary.startsWith("delete")) {
                assertTrue(storage.attempts.contains("delete view file"))
                assertFalse(storage.attempts.contains("metadata"))
            }
            storage.fail = null
            assertTrue(boundary, storage.coordinator().resume())
            assertFalse(storage.marker.exists())
            assertTrue(storage.aliases.isEmpty())
            assertFalse(storage.checked)
            storage.vault.requireNoVaultArtifacts()
            storage.view.requireNoVaultArtifacts()
            storage.coordinator().requireNoPendingErase()
            storage.vault.writeText("new signer")
            storage.aliases += "vault"
            assertFalse(storage.coordinator().resume())
            assertEquals("new signer", storage.vault.readText())
            assertEquals(setOf("vault"), storage.aliases)
        }
    }

    @Test
    fun unreadableMarkerBlocksProvisioningWithoutDeletingAFileOrKey() {
        val storage = Storage(folder.newFolder())
        storage.marker.writeText("bad")
        val restarted = storage.coordinator()
        assertThrows(ErasePending::class.java, restarted::requireNoPendingErase)
        assertThrows(ErasePending::class.java) { restarted.resume() }
        assertTrue(storage.attempts.isEmpty())
        assertTrue(storage.vault.exists())
        assertEquals(2, storage.aliases.size)
    }

    @Test
    fun artifactCheckIncludesAtomicFileSiblings() {
        val storage = Storage(folder.newFolder())
        storage.vault.delete()
        for (suffix in listOf(".bak", ".new")) {
            val extra = File(storage.vault.path + suffix)
            extra.writeText("retained")
            assertThrows(IllegalStateException::class.java) {
                storage.vault.requireNoVaultArtifacts()
            }
            assertTrue(extra.delete())
        }
        storage.vault.requireNoVaultArtifacts()
    }
}
