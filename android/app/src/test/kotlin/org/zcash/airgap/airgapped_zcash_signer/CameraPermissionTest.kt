package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.assertEquals
import org.junit.Test
import org.zcash.airgap.airgapped_zcash_signer.CameraPermission.Answer

class CameraPermissionTest {
    private val instant = 40L // A blocked request answers without showing a prompt.
    private val human = 2_500L // Someone read the prompt and answered it.

    private fun classify(granted: Boolean?, before: Boolean, after: Boolean, millis: Long = human) =
        CameraPermission.classify(granted, before, after, millis)

    @Test
    fun grantedIsGranted() {
        assertEquals(Answer.GRANTED, classify(true, before = false, after = false))
        assertEquals(Answer.GRANTED, classify(true, before = true, after = false, millis = instant))
    }

    @Test
    fun aCancelledPromptCanBeShownAgain() {
        assertEquals(Answer.DENIED, classify(null, before = false, after = false, millis = instant))
    }

    @Test
    fun aFirstExplicitDenialCanBeAskedAgain() {
        assertEquals(Answer.DENIED, classify(false, before = false, after = true))
        assertEquals(Answer.DENIED, classify(false, before = true, after = true))
    }

    @Test
    fun aSecondExplicitDenialIsBlocked() {
        assertEquals(Answer.BLOCKED, classify(false, before = true, after = false))
    }

    @Test
    fun aDismissedPromptIsNotBlocked() {
        // Tapping outside the prompt: denied, and the rationale flag stays false.
        assertEquals(Answer.DENIED, classify(false, before = false, after = false))
        assertEquals(
            Answer.DENIED,
            classify(
                false,
                before = false,
                after = false,
                millis = CameraPermission.NO_PROMPT_MILLIS,
            ),
        )
    }

    @Test
    fun aRequestAnsweredWithoutAPromptIsBlocked() {
        // Blocked earlier, even in an earlier session: Android answers at once.
        assertEquals(
            Answer.BLOCKED,
            classify(false, before = false, after = false, millis = instant),
        )
    }

    @Test
    fun statusesMatchTheDartSide() {
        assertEquals(listOf("granted", "denied", "blocked"), Answer.entries.map { it.status })
    }
}
