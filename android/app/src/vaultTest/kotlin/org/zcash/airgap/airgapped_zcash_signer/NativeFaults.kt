package org.zcash.airgap.airgapped_zcash_signer

import android.os.FileObserver
import java.io.File

/**
 * Self-test fault hooks of the Rust library (`rust/src/selftest.rs`), bound by its `JNI_OnLoad`
 * only in libraries built with `--cfg zigner_selftest`. This source set exists only in the isolated
 * `.vault_test` debug application.
 */
object NativeFaults {
    const val NONE = 0
    const val PENDING_OUT_OF_MEMORY = 1
    const val PANIC = 2
    const val CHECKPOINT = 3

    @JvmStatic external fun setFault(fault: Int)

    @JvmStatic external fun checkpointDone(nonce: Long)

    /**
     * Releases a held checkpoint once the memory scanner has created
     * `files/checkpoint-<nonce>.done` (through `run-as`).
     */
    @Synchronized
    fun watchCheckpoints(filesDir: File) {
        if (observer != null) return
        val done = Regex("^checkpoint-(\\d{1,19})\\.done$")
        observer =
            object : FileObserver(filesDir, CREATE or MOVED_TO) {
                    override fun onEvent(event: Int, path: String?) {
                        val nonce =
                            path?.let { done.matchEntire(it) }?.groupValues?.get(1)?.toLongOrNull()
                                ?: return
                        if (File(filesDir, path).delete()) checkpointDone(nonce)
                    }
                }
                .also { it.startWatching() }
    }

    // One observer for the isolated app process, even if the Activity is recreated.
    private var observer: FileObserver? = null
}
