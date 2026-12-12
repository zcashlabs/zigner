package org.zcash.airgap.airgapped_zcash_signer

import javax.crypto.AEADBadTagException
import org.junit.Assert.*
import org.junit.Test

class VaultMessagesTest {
    @Test
    fun onlyAuthoredMessagesAreForwarded() {
        assertEquals(
            "Type erase to confirm.",
            VaultMessages.safe(VaultUserError("Type erase to confirm.")),
        )
        for (error in
            listOf(
                IllegalStateException("internal detail"),
                IllegalArgumentException("internal detail"),
                RuntimeException("internal detail"),
                OutOfMemoryError("internal detail"),
            )) {
            assertEquals(VaultMessages.GENERIC, VaultMessages.safe(error))
        }
        assertTrue(VaultMessages.safe(AEADBadTagException("tag")).contains("integrity"))
    }

    @Test
    fun nativeCodesComeFromAClosedSet() {
        for (code in
            listOf(
                "E_PAYLOAD",
                "E_POLICY",
                "E_DIGEST",
                "E_ACCOUNT",
                "E_INTERRUPTED",
                "E_INTERNAL",
            )) {
            assertEquals(code, NativeErrors.code(IllegalStateException(code)))
        }
        assertEquals(
            NativeErrors.INTERNAL,
            NativeErrors.code(IllegalStateException("E_SECRET seed bytes")),
        )
        assertEquals(NativeErrors.INTERNAL, NativeErrors.code(IllegalArgumentException("E_POLICY")))
        assertEquals(NativeErrors.INTERNAL, NativeErrors.code(UnsatisfiedLinkError("E_POLICY")))
        assertEquals(
            "This request does not match the one you reviewed. Nothing was signed.",
            NativeErrors.message("E_DIGEST"),
        )
        assertEquals(
            "This request failed Zigner's safety checks. Nothing was signed.",
            NativeErrors.message("E_POLICY"),
        )
    }
}
