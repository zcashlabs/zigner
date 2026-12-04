package org.zcash.airgap.airgapped_zcash_signer

import java.io.File

/**
 * Self-test fault hooks of the Rust library (`rust/src/selftest.rs`), bound by
 * its `JNI_OnLoad` only in libraries built with `--cfg zigner_selftest`. This
 * source set exists only in the isolated `.vault_test` debug application.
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
    fun watchCheckpoints(filesDir: File) {
        Thread({
            val done = Regex("^checkpoint-(\\d+)\\.done$")
            while (true) {
                filesDir.listFiles()?.forEach { file ->
                    done.matchEntire(file.name)?.let { match ->
                        file.delete()
                        checkpointDone(match.groupValues[1].toLong())
                    }
                }
                Thread.sleep(200)
            }
        }, "zigner-selftest-checkpoints").apply { isDaemon = true }.start()
    }
}
