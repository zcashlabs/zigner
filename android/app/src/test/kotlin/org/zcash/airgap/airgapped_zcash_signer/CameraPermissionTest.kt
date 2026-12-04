package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.assertEquals
import org.junit.Test
import org.zcash.airgap.airgapped_zcash_signer.CameraPermission.Answer

class CameraPermissionTest {
    private fun classify(granted: Boolean?, before: Boolean, after: Boolean, unclearBefore: Boolean = false) =
        CameraPermission.classify(granted, before, after, unclearBefore)

    @Test fun grantedIsGranted() {
        assertEquals(Answer.GRANTED, classify(true, before = false, after = false))
        assertEquals(Answer.GRANTED, classify(true, before = true, after = false, unclearBefore = true))
    }

    @Test fun aCancelledPromptCanBeShownAgain() {
        assertEquals("denied", classify(null, before = false, after = false, unclearBefore = true).status)
    }

    @Test fun aFirstExplicitDenialCanBeAskedAgain() {
        assertEquals(Answer.DENIED, classify(false, before = false, after = true))
        assertEquals(Answer.DENIED, classify(false, before = true, after = true))
    }

    @Test fun aSecondExplicitDenialIsBlocked() {
        assertEquals(Answer.BLOCKED, classify(false, before = true, after = false))
    }

    @Test fun aDismissedFirstPromptIsNotBlocked() {
        // Tapping outside the first prompt: denied, and the rationale flag stays false.
        val answer = classify(false, before = false, after = false)
        assertEquals(Answer.UNCLEAR_DENIAL, answer)
        assertEquals("denied", answer.status)
    }

    @Test fun aSecondUnclearDenialInARowIsBlocked() {
        // An already blocked prompt returns at once with the same flags; asking again cannot help.
        assertEquals(Answer.BLOCKED, classify(false, before = false, after = false, unclearBefore = true))
    }
}
