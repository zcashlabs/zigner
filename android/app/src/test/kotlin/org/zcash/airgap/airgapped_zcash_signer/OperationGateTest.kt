package org.zcash.airgap.airgapped_zcash_signer

import org.junit.Assert.*
import org.junit.Test

class OperationGateTest {
    private class RecordingReply : Reply {
        val replies = mutableListOf<String>()

        override fun success(value: Any?) =
            record("success:${if (value is ExportSignReply) "export:${value.value}" else value}")

        override fun error(code: String, message: String) = record("error:$code")

        override fun notImplemented() = record("notImplemented")

        private fun record(reply: String) {
            // A second reply would crash the Flutter embedding.
            check(replies.isEmpty()) { "second reply: $reply after $replies" }
            replies += reply
        }
    }

    private class Harness {
        var now = 1_000L
        val tasks = mutableListOf<Pair<Long, Runnable>>()
        val signals = mutableListOf<Pair<Int, Boolean>>()
        val dispatched = mutableListOf<Pair<Operation, Any>>()
        val events = mutableListOf<String>()
        val gate =
            OperationGate(
                clock = { now },
                schedule = { delay, task -> tasks += (now + delay) to task },
                authorizationEndedSignal = { id, authorized ->
                    signals += id to authorized
                    events += "ended:$authorized"
                },
                dispatch = { op, authorized ->
                    dispatched += op to authorized
                    events += "dispatch"
                },
            )
        val activity = Any()
        var prompts = 0
        var cancelled = 0

        init {
            gate.foreground(activity)
        }

        fun reserve(method: String = "signBatch", opId: Int = 7): Pair<Operation, RecordingReply> {
            val reply = RecordingReply()
            return gate.reserve(method, opId, reply)!! to reply
        }

        fun prompt(op: Operation): Boolean {
            prompts++
            return gate.beginPrompt(op, Cancellable { cancelled++ })
        }

        /** Runs the scheduled tasks that are due, as the main looper would. */
        fun runDue() {
            val due = tasks.filter { it.first <= now }
            tasks.removeAll(due)
            due.forEach { it.second.run() }
        }

        /**
         * Runs every scheduled task, even early (a looper that was delayed or ran out of order is
         * not assumed).
         */
        fun runAll() {
            val all = tasks.toList()
            tasks.clear()
            all.forEach { it.second.run() }
        }
    }

    @Test
    fun foregroundSuccessEndsAuthorizationBeforeDispatchAndRepliesOnce() {
        val h = Harness()
        val (op, reply) = h.reserve()
        assertTrue(h.prompt(op))
        assertTrue(h.gate.prompting)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        assertEquals(listOf("ended:true", "dispatch"), h.events)
        h.gate.complete(op, Outcome.Success(mapOf("ok" to 1)))
        h.gate.complete(op, Outcome.Success("again"))
        assertEquals(listOf("success:export:{ok=1}"), reply.replies)
        assertEquals(listOf(7 to true), h.signals)
        assertNull(h.gate.current)
    }

    @Test
    fun busyWhileAnOperationIsReserved() {
        val h = Harness()
        h.reserve()
        assertNull(h.gate.reserve("status", null, RecordingReply()))
    }

    @Test
    fun aTimedOutUnlockCannotLeaveLateViewingKeysOrReleaseAdmissionBeforeCleanup() {
        val h = Harness()
        val (op, reply) = h.reserve("unlock")
        assertTrue(h.prompt(op))
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        val worker = ArrayDeque<() -> Unit>()
        var keysLoaded = false
        // The worker passed its last validity check before the timeout.
        worker.addLast { keysLoaded = true }
        val clearAfterWork: ((Boolean) -> Unit) -> Unit = { complete ->
            worker.addLast {
                keysLoaded = false
                complete(true)
            }
        }
        h.gate.recoverReply(1, op.opId, clearAfterWork)
        h.gate.recoverReply(1, op.opId, clearAfterWork)
        assertFalse(op.valid.get())
        worker.removeFirst()()
        assertTrue(keysLoaded)
        h.gate.complete(op, Outcome.Success(true))
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
        assertEquals(false, h.gate.state()["idle"])
        assertNull(h.gate.reserve("status", null, RecordingReply()))
        worker.removeFirst()()
        assertFalse(keysLoaded)
        assertTrue(worker.isEmpty())
        assertEquals(true, h.gate.state()["idle"])
        assertEquals(1, h.gate.state()["recoveredReply"])
        h.gate.recoverReply(1, op.opId, clearAfterWork)
        assertTrue(worker.isEmpty())
    }

    @Test
    fun aDroppedReplyAfterReleaseStillRequiresSuccessfulCleanup() {
        val h = Harness()
        val (op, _) = h.reserve("unlock")
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        h.gate.complete(op, Outcome.Success(true))
        h.gate.recoverReply(3, op.opId) { complete -> complete(false) }
        assertEquals(false, h.gate.state()["idle"])
        assertNull(h.gate.reserve("unlock", 8, RecordingReply()))
        h.gate.recoverReply(3, op.opId) { complete -> complete(true) }
        assertEquals(3, h.gate.state()["recoveredReply"])
        val (fresh, _) = h.reserve("unlock", 8)
        h.gate.recoverReply(2, op.opId) { error("old cleanup request") }
        assertTrue(fresh.valid.get())
    }

    @Test
    fun abandonedPracticeAndRepairWipeBuffersBeforeAdmissionReopens() {
        for (method in listOf("practiceBackup", "prepareViewKeys")) {
            val h = Harness()
            val (op, reply) = h.reserve(method)
            h.prompt(op)
            h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
            val drafts = VaultDrafts()
            val bytes = byteArrayOf(1, 2, 3)
            var cleanup: (() -> Unit)? = null
            h.gate.recoverReply(1, op.opId) { complete ->
                cleanup = {
                    drafts.clearDraft()
                    complete(true)
                }
            }
            // Simulate the authorized operation publishing after the timeout.
            if (method == "practiceBackup") drafts.draft = Draft(DraftKind.PRACTICE, bytes)
            else drafts.pendingViewKeys = bytes
            h.gate.complete(op, Outcome.Success(true))
            assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
            assertNull(h.gate.reserve("status", null, RecordingReply()))
            checkNotNull(cleanup)()
            assertArrayEquals(ByteArray(bytes.size), bytes)
            assertNull(drafts.draft)
            assertNull(drafts.pendingViewKeys)
            assertNotNull(h.gate.reserve("status", null, RecordingReply()))
        }
    }

    @Test
    fun foregroundWorkStillPreparingCannotPromptAfterABackgroundRoundTrip() {
        val h = Harness()
        val (op, reply) = h.reserve("exportAccount")
        h.gate.background()
        h.gate.foreground(h.activity)
        assertFalse(h.prompt(op))
        assertTrue(h.dispatched.isEmpty())
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
    }

    @Test
    fun expiryDuringThePromptCancelsOnlyThatPromptAndNeverDecrypts() {
        val h = Harness()
        val (op, reply) = h.reserve()
        assertTrue(h.prompt(op))
        h.now += OperationGate.OPERATION_BUDGET_MILLIS + 1
        h.runDue()
        assertEquals(1, h.cancelled)
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
        assertEquals(listOf(7 to false), h.signals)
        // The cancellation error and a late success arrive afterwards: ignored.
        h.gate.authenticationError(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        assertTrue(h.dispatched.isEmpty())
        assertEquals(1, h.signals.size)
    }

    @Test
    fun expiryWhileParkedDiscardsTheAuthorization() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.background()
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
        assertNotNull(op.parked)
        h.now += OperationGate.PARK_MILLIS + 1
        h.runDue()
        assertNull(op.parked)
        h.gate.foreground(h.activity)
        assertTrue(h.dispatched.isEmpty())
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
        assertEquals(listOf(7 to false), h.signals)
    }

    @Test
    fun expiryDuringNativeWorkDiscardsTheResult() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        h.now += OperationGate.OPERATION_BUDGET_MILLIS + 1
        h.runDue()
        assertNull(h.gate.reserve("status", null, RecordingReply()))
        h.gate.complete(op, Outcome.Success(listOf("UR:PART")))
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
        assertEquals(listOf(7 to true), h.signals)
    }

    @Test
    fun pastTheDeadlineAWorkerIsNotAdmittedEvenIfTheExpiryTaskHasNotRun() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        h.now += OperationGate.OPERATION_BUDGET_MILLIS + 1
        var decrypts = 0
        var natives = 0
        val worker =
            SeedWorker(
                { _, c ->
                    decrypts++
                    c
                },
                CountingNative { natives++ },
                { h.now },
                { "failed" },
            )
        val outcome = worker.run(op, "cipher", ByteArray(4), SeedJob.Export)
        assertSame(Outcome.Interrupted, outcome)
        assertEquals(0, decrypts)
        assertEquals(0, natives)
        // A delivered result is still refused by the deadline check in complete.
        h.gate.complete(op, Outcome.Success(listOf("UR:PART")))
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
    }

    @Test
    fun lateCredentialSuccessAfterExpiryDoesNotDecrypt() {
        val h = Harness()
        val (op, _) = h.reserve()
        h.prompt(op)
        h.now += OperationGate.OPERATION_BUDGET_MILLIS + 1
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
        assertTrue(h.dispatched.isEmpty())
        assertNull(op.parked)
    }

    @Test
    fun anOldPromptsCancellationErrorCannotTouchANewPrompt() {
        val h = Harness()
        val (old, oldReply) = h.reserve(opId = 1)
        h.prompt(old)
        h.gate.authenticationError(old)
        assertEquals(listOf("error:AUTH_CANCELLED"), oldReply.replies)
        val (new, newReply) = h.reserve(opId = 2)
        assertTrue(h.prompt(new))
        h.gate.authenticationError(old)
        h.gate.authenticationSucceeded(old, "stale", deviceCredential = false)
        h.gate.complete(old, Outcome.Success("stale"))
        assertSame(new, h.gate.current)
        assertTrue(h.gate.prompting)
        assertTrue(newReply.replies.isEmpty())
        assertTrue(h.dispatched.isEmpty())
        assertEquals(listOf(1 to false), h.signals)
    }

    @Test
    fun deviceCredentialSuccessBeforeResumeIsParkedThenDispatched() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.background() // The credential Activity stops Zigner.
        assertTrue(op.valid.get())
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
        assertTrue(h.dispatched.isEmpty())
        assertTrue(h.signals.isEmpty())
        h.gate.foreground(h.activity)
        assertEquals(listOf("ended:true", "dispatch"), h.events)
        assertNull(op.parked)
        h.gate.complete(op, Outcome.Success(listOf("UR:A")))
        assertEquals(listOf("success:export:[UR:A]"), reply.replies)
    }

    @Test
    fun biometricSuccessWhileStoppedIsInterruptedNotParked() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.background()
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        assertNull(op.parked)
        assertTrue(h.dispatched.isEmpty())
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
        assertEquals(listOf(7 to false), h.signals)
    }

    @Test
    fun foregroundAfterTheParkingDeadlineButBeforeItsTaskIsInterrupted() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.background()
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
        h.now += OperationGate.PARK_MILLIS + 1
        h.gate.foreground(h.activity)
        assertTrue(h.dispatched.isEmpty())
        assertNull(op.parked)
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
    }

    @Test
    fun foregroundFromAnotherActivityInstanceIsInterrupted() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.background()
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
        h.gate.foreground(Any())
        assertTrue(h.dispatched.isEmpty())
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
    }

    @Test
    fun stopAfterAuthorizationInterruptsEvenANativeError() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        h.gate.background()
        assertFalse(op.valid.get())
        h.gate.complete(op, Outcome.Failure("VAULT_ERROR", "native"))
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
    }

    @Test
    fun stopBetweenWorkerCompletionAndTheCompletionRunnableIsInterrupted() {
        val h = Harness()
        val (op, reply) = h.reserve()
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        val outcome = Outcome.Success(listOf("UR:A")) // Computed by the worker…
        h.gate.background() // …then a stop runs before the posted completion.
        h.gate.complete(op, outcome)
        assertEquals(listOf("error:VAULT_INTERRUPTED"), reply.replies)
    }

    @Test
    fun destroyAtEachStageReleasesTheReservationWithoutReplying() {
        for (stage in 0..3) {
            val h = Harness()
            val (op, reply) = h.reserve()
            if (stage >= 1) h.prompt(op)
            if (stage >= 2) {
                h.gate.background()
                h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
            }
            if (stage >= 3) h.gate.foreground(h.activity)
            h.gate.close()
            assertNull(h.gate.current)
            assertNull(op.parked)
            assertFalse(op.valid.get())
            h.gate.complete(op, Outcome.Success("late"))
            h.runAll()
            assertTrue("stage $stage: ${reply.replies}", reply.replies.isEmpty())
            // Only a dispatch before the close ends the authorization interval.
            assertEquals(
                "stage $stage",
                if (stage == 3) listOf(7 to true) else emptyList(),
                h.signals,
            )
            assertNull(h.gate.reserve("status", null, RecordingReply()))
        }
    }

    @Test
    fun lateTimeoutsOfAnOldOperationLeaveANewReservationUntouched() {
        val h = Harness()
        val (old, _) = h.reserve(opId = 1)
        h.prompt(old)
        h.gate.background()
        h.gate.authenticationSucceeded(old, "cipher", deviceCredential = true)
        h.gate.foreground(h.activity)
        h.gate.complete(old, Outcome.Success(listOf("UR:A")))
        val oldTasks = h.tasks.toList()
        val (new, newReply) = h.reserve(opId = 2)
        h.now += OperationGate.OPERATION_BUDGET_MILLIS / 2
        oldTasks.forEach {
            it.second.run()
        } // The old operation's expiry and parking tasks fire late.
        assertSame(new, h.gate.current)
        assertTrue(new.valid.get())
        assertTrue(newReply.replies.isEmpty())
    }

    @Test
    fun anOperationAfterAnInterruptedOneIsNotAffected() {
        val h = Harness()
        val (old, _) = h.reserve(opId = 1)
        h.prompt(old)
        h.gate.authenticationSucceeded(old, "cipher", deviceCredential = false)
        h.gate.background()
        h.gate.complete(old, Outcome.Success(listOf("UR:A")))
        h.gate.foreground(h.activity)
        val (new, reply) = h.reserve(opId = 2)
        assertTrue(h.prompt(new))
        h.gate.authenticationSucceeded(new, "cipher", deviceCredential = false)
        h.gate.complete(new, Outcome.Success(listOf("UR:B")))
        assertEquals(listOf("success:export:[UR:B]"), reply.replies)
    }

    @Test
    fun theParkedAuthorizationIsReleasedOnEveryTerminalPath() {
        val paths =
            listOf<(Harness, Operation) -> Unit>(
                { h, _ -> h.gate.foreground(h.activity) },
                { h, _ ->
                    h.now += OperationGate.PARK_MILLIS + 1
                    h.runDue()
                },
                { h, _ -> h.gate.close() },
                { h, _ -> h.gate.foreground(Any()) },
                { h, _ ->
                    h.now += OperationGate.OPERATION_BUDGET_MILLIS + 1
                    h.runAll()
                },
            )
        for (path in paths) {
            val h = Harness()
            val (op, _) = h.reserve()
            h.prompt(op)
            h.gate.background()
            h.gate.authenticationSucceeded(op, "cipher", deviceCredential = true)
            assertNotNull(op.parked)
            path(h, op)
            assertNull(op.parked)
        }
    }

    @Test
    fun aPromptIsRefusedInTheBackground() {
        val h = Harness()
        h.gate.background()
        val (op, reply) = h.reserve("unlock")
        assertFalse(h.prompt(op))
        assertEquals(listOf("error:VAULT_ERROR"), reply.replies)
        assertEquals(listOf(7 to false), h.signals)
    }

    @Test
    fun otherMethodsKeepTheirRealOutcomeAcrossABackground() {
        val h = Harness()
        val (op, reply) = h.reserve("erase")
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "cipher", deviceCredential = false)
        h.gate.background()
        assertTrue(op.valid.get())
        h.gate.complete(op, Outcome.Success(null))
        assertEquals(listOf("success:null"), reply.replies)
        // Saving starts only after returning from the device credential activity.
        h.gate.foreground(h.activity)
        val dispatches = h.dispatched.size
        val (save, saveReply) = h.reserve("save", opId = 8)
        assertTrue(h.prompt(save))
        h.gate.background()
        h.gate.authenticationSucceeded(save, "cipher", deviceCredential = true)
        assertEquals(dispatches, h.dispatched.size)
        h.gate.foreground(h.activity)
        assertEquals(save, h.dispatched.last().first)
        h.gate.complete(save, Outcome.Success(null))
        assertEquals(listOf("success:null"), saveReply.replies)
    }

    @Test
    fun authorizationEndedIsSentExactlyOncePerAuthenticatedOperation() {
        val h = Harness()
        var id = 0
        fun run(method: String, steps: (Operation) -> Unit) {
            val (op, _) = h.reserve(method, opId = ++id)
            steps(op)
            h.gate.complete(op, Outcome.Failure("VAULT_ERROR", "x"))
            assertEquals("$method #$id", 1, h.signals.count { it.first == id })
        }
        run("unlock") { h.prompt(it) }
        run("unlock") {
            h.prompt(it)
            h.gate.authenticationError(it)
        }
        run("signBatch") {
            h.prompt(it)
            h.gate.authenticationSucceeded(it, "c", false)
        }
        run("exportAccount") { /* pre-prompt failure */ }
        val (status, _) = h.reserve("status", opId = 99)
        h.gate.complete(status, Outcome.Success(null))
        assertTrue(h.signals.none { it.first == 99 })
    }

    @Test
    fun aFailingReplyIsNeverRetried() {
        val h = Harness()
        var attempts = 0
        val throwing =
            object : Reply {
                override fun success(value: Any?) {
                    attempts++
                    throw IllegalStateException("encoding failed")
                }

                override fun error(code: String, message: String) {
                    attempts++
                }

                override fun notImplemented() {
                    attempts++
                }
            }
        val op = h.gate.reserve("exportAccount", 1, throwing)!!
        h.prompt(op)
        h.gate.authenticationSucceeded(op, "c", false)
        h.gate.complete(op, Outcome.Success(listOf("UR:A")))
        assertEquals(1, attempts)
        assertNull(h.gate.current)
    }
}

internal class CountingNative(private val onCall: () -> Unit) : NativeSignerApi {
    override fun abiVersion() = 2

    override fun exportAccount(payload: ByteArray, account: Int): Array<String?> {
        onCall()
        return arrayOf("UR:X/1")
    }

    override fun signBatch(
        payload: ByteArray,
        cbor: ByteArray,
        digest: ByteArray,
        reviewDigest: ByteArray,
        account: Int,
    ): Array<String?> {
        onCall()
        return arrayOf("ab", "1", "UR:X/1")
    }

    override fun deriveViewKeys(payload: ByteArray, account: Int): ByteArray {
        onCall()
        return ByteArray(ViewKeyEnvelope.KEYS_BYTES) { 7 }
    }

    override fun loadViewKeys(blob: ByteArray) {
        onCall()
        blob.fill(0)
    }

    override fun clearViewKeys() {}
}
