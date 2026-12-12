package org.zcash.airgap.airgapped_zcash_signer

import java.util.concurrent.atomic.AtomicBoolean

/** A reply to Flutter; production wraps `MethodChannel.Result`. */
internal interface Reply {
    fun success(value: Any?)

    fun error(code: String, message: String)

    fun notImplemented()
}

/** Cancels one operation's system prompt. */
internal fun interface Cancellable {
    fun cancel()
}

internal sealed class Outcome {
    class Success(val value: Any?) : Outcome()

    class Failure(val code: String, val message: String) : Outcome()

    object Interrupted : Outcome()

    object NotImplemented : Outcome()
}

/** Thrown on the worker when an export or signing operation may no longer proceed. */
internal class Interrupted : RuntimeException()

internal class Operation(
    val method: String,
    /** Dart's sequence token, echoed in `authorizationEnded`. */
    val opId: Int?,
    val reply: Reply,
    /** Elapsed-realtime deadline; `Long.MAX_VALUE` for operations without one. */
    val deadline: Long,
) {
    val exportSign = method in OperationGate.EXPORT_SIGN
    val authenticated = method in OperationGate.AUTHENTICATED
    val foregroundOnly = exportSign || method == "unlock" || method == "practiceBackup"

    // Handed from the vault worker to the main thread and back exactly once.
    val authorizedWork = java.util.concurrent.atomic.AtomicReference<((Any) -> Outcome)?>(null)

    /** Written on the main thread, read by the worker. */
    val valid = AtomicBoolean(true)

    // Owned by the main thread.
    internal var phase = Phase.PREPARING
    internal var signal: Cancellable? = null
    internal var parked: Parked? = null
    internal var authorizationEnded = false
    internal var completed = false
    internal var timeout: Runnable? = null
    internal var parkingTimeout: Runnable? = null

    /** The worker's admission check: still valid and within the deadline. */
    fun admissible(now: Long) = valid.get() && now <= deadline

    enum class Phase {
        PREPARING,
        PROMPTING,
        PARKED,
        RUNNING,
    }

    class Parked(val authorized: Any, val activity: Any?, val deadline: Long)
}

/**
 * The single-operation reservation and the post-authorization cancellation of export and signing.
 * All state is owned by the main thread; the worker only reads `Operation.valid` and the deadline.
 *
 * - Only `complete` for the current operation releases the reservation, so a stale callback,
 *   timeout or worker result can never clear a newer one.
 * - Export and signing start work only while Zigner is in the foreground. A stop, close or deadline
 *   after authorization invalidates the operation, and invalidation takes precedence over both
 *   success and failure: the reply is `VAULT_INTERRUPTED`.
 * - `authorizationEnded` is sent exactly once per authenticated operation, when the prompt interval
 *   ends (before any decrypt), so Dart never waits for the reply to know the prompt is over.
 */
internal class OperationGate(
    private val clock: () -> Long,
    private val schedule: (delayMillis: Long, task: Runnable) -> Unit,
    private val authorizationEndedSignal: (opId: Int, authorized: Boolean) -> Unit,
    private val dispatch: (Operation, authorized: Any) -> Unit,
    private val cancelScheduled: (Runnable) -> Unit = {},
    private val onComplete: (Operation) -> Unit = {},
) {
    var current: Operation? = null
        private set

    private var foreground = true
    private var activity: Any? = null
    private var closed = false
    private var replyRecoveryPending = false
    private var replyCleanupRunning = false
    private var recoveredReply = 0

    fun state() =
        mapOf("idle" to idle(), "opId" to current?.opId, "recoveredReply" to recoveredReply)

    private fun idle() = !closed && current == null && !replyRecoveryPending

    fun recoverReply(id: Int, opId: Int?, clearAfterWork: ((Boolean) -> Unit) -> Unit) {
        if (closed || id <= recoveredReply || replyCleanupRunning) return
        replyRecoveryPending = true
        replyCleanupRunning = true
        val op = current
        if (opId != null && op != null && op.opId == opId) {
            // A mutation past authorization must settle. A discarded unlock must not publish keys.
            if (op.foregroundOnly || op.phase != Operation.Phase.RUNNING) op.valid.set(false)
            if (op.phase == Operation.Phase.PROMPTING || op.phase == Operation.Phase.PARKED) {
                complete(op, Outcome.Interrupted)
            }
        }
        clearAfterWork { cleared ->
            replyCleanupRunning = false
            if (cleared) {
                recoveredReply = id
                replyRecoveryPending = false
            }
        }
    }

    val prompting
        get() = current?.phase == Operation.Phase.PROMPTING

    /** Reserves the single operation slot, or returns null if busy. */
    fun reserve(method: String, opId: Int?, reply: Reply): Operation? {
        if (!idle()) return null
        val authenticated = method in AUTHENTICATED
        val deadline = if (authenticated) clock() + OPERATION_BUDGET_MILLIS else Long.MAX_VALUE
        val op = Operation(method, opId, reply, deadline)
        current = op
        if (authenticated) {
            val timeout = Runnable { expire(op) }
            op.timeout = timeout
            schedule(OPERATION_BUDGET_MILLIS, timeout)
        }
        return op
    }

    private fun admissible(op: Operation) =
        current === op && !op.completed && op.admissible(clock())

    /** Before showing a prompt. Returns false if the operation was completed instead. */
    fun beginPrompt(op: Operation, signal: Cancellable): Boolean {
        if (current !== op || op.phase != Operation.Phase.PREPARING) return false
        when {
            closed || !admissible(op) -> complete(op, Outcome.Interrupted)
            !foreground -> complete(op, Outcome.Failure("VAULT_ERROR", RETURN_TO_ZIGNER))
            else -> {
                op.signal = signal
                op.phase = Operation.Phase.PROMPTING
                return true
            }
        }
        return false
    }

    fun authenticationSucceeded(op: Operation, authorized: Any, deviceCredential: Boolean) {
        if (current !== op || op.phase != Operation.Phase.PROMPTING) return
        op.signal = null
        when {
            !admissible(op) -> complete(op, Outcome.Interrupted)
            foreground -> start(op, authorized)
            // Returning from the device-credential screen stops the Activity;
            // hold the authorization until Zigner is visible again.
            deviceCredential -> {
                val deadline = minOf(op.deadline, clock() + PARK_MILLIS)
                op.parked = Operation.Parked(authorized, activity, deadline)
                op.phase = Operation.Phase.PARKED
                val timeout = Runnable { parkingExpired(op) }
                op.parkingTimeout = timeout
                schedule(maxOf(0L, deadline - clock()), timeout)
            }
            else -> {
                op.valid.set(false)
                complete(op, Outcome.Interrupted)
            }
        }
    }

    fun authenticationError(op: Operation) {
        if (current !== op || op.phase != Operation.Phase.PROMPTING) return
        op.signal = null
        complete(op, Outcome.Failure("AUTH_CANCELLED", AUTH_CANCELLED_MESSAGE))
    }

    fun foreground(activity: Any) {
        foreground = true
        this.activity = activity
        val op = current ?: return
        val parked = op.parked ?: return
        op.parked = null
        op.parkingTimeout?.let(cancelScheduled)
        op.parkingTimeout = null
        if (admissible(op) && parked.activity === activity && clock() <= parked.deadline) {
            start(op, parked.authorized)
        } else {
            op.valid.set(false)
            complete(op, Outcome.Interrupted)
        }
    }

    fun background() {
        foreground = false
        val op = current ?: return
        if (
            op.phase == Operation.Phase.PARKED ||
                (op.foregroundOnly &&
                    (op.phase == Operation.Phase.PREPARING || op.phase == Operation.Phase.RUNNING))
        )
            op.valid.set(false)
    }

    fun close() {
        closed = true
        val op = current ?: return
        op.valid.set(false)
        complete(op, Outcome.Interrupted)
    }

    private fun start(op: Operation, authorized: Any) {
        op.phase = Operation.Phase.RUNNING
        if (!op.foregroundOnly) {
            // Once a vault mutation starts, report whether it actually committed.
            op.timeout?.let(cancelScheduled)
            op.timeout = null
        }
        endAuthorization(op, true)
        dispatch(op, authorized)
    }

    private fun parkingExpired(op: Operation) {
        if (current !== op || op.completed || op.parked == null) return
        op.valid.set(false)
        complete(op, Outcome.Interrupted)
    }

    private fun expire(op: Operation) {
        if (current !== op || op.timeout == null) return
        op.timeout = null
        op.valid.set(false)
        // Keep admission closed until a worker already in flight acknowledges cancellation.
        if (op.phase == Operation.Phase.PROMPTING || op.phase == Operation.Phase.PARKED) {
            complete(op, Outcome.Interrupted)
        }
    }

    private fun endAuthorization(op: Operation, authorized: Boolean) {
        if (!op.authenticated || op.authorizationEnded) return
        op.authorizationEnded = true
        // After close the Flutter engine is gone; there is no one to tell.
        if (!closed) op.opId?.let { authorizationEndedSignal(it, authorized) }
    }

    /** The only reply path. Runs once per operation, on the main thread. */
    fun complete(op: Operation, outcome: Outcome) {
        if (current !== op || op.completed) return
        val interrupted =
            (op.foregroundOnly || op.phase == Operation.Phase.PREPARING) && !admissible(op)
        op.completed = true
        op.timeout?.let(cancelScheduled)
        op.parkingTimeout?.let(cancelScheduled)
        op.timeout = null
        op.parkingTimeout = null
        op.authorizedWork.set(null)
        op.valid.set(false)
        val signal = op.signal
        op.signal = null
        op.parked = null
        // Clear the reservation before cancellation can reenter a prompt callback.
        current = null
        signal?.cancel()
        endAuthorization(op, false)
        onComplete(op)
        if (closed) return
        val delivered = if (interrupted) Outcome.Interrupted else outcome
        try {
            when (delivered) {
                is Outcome.Success ->
                    op.reply.success(
                        if (op.exportSign && delivered.value != null)
                            ExportSignReply(delivered.value)
                        else delivered.value
                    )
                is Outcome.Failure -> op.reply.error(delivered.code, delivered.message)
                Outcome.Interrupted -> op.reply.error("VAULT_INTERRUPTED", INTERRUPTED_MESSAGE)
                Outcome.NotImplemented -> op.reply.notImplemented()
            }
        } catch (_: Throwable) {
            // Never retried: the reply may already be partly submitted.
        }
    }

    companion object {
        /**
         * The seed operations: their prompt authorizes a decryption whose plaintext goes straight
         * to Rust, so they run only in the foreground, within a deadline, through [SeedWorker].
         */
        val EXPORT_SIGN = setOf("exportAccount", "signBatch", "prepareViewKeys")
        val AUTHENTICATED =
            setOf(
                "save",
                "unlock",
                "practiceBackup",
                "erase",
                "exportAccount",
                "signBatch",
                "prepareViewKeys",
                "sealViewKeys",
            )
        const val OPERATION_BUDGET_MILLIS = 150_000L
        const val PARK_MILLIS = 15_000L
        const val RETURN_TO_ZIGNER = "Return to Zigner before unlocking your signer."
        const val AUTH_CANCELLED_MESSAGE =
            "Authentication was cancelled or unavailable. Your signer has not been unlocked."
        const val INTERRUPTED_MESSAGE =
            "Zigner was locked because you left it. Nothing was signed or exported. Unlock and try again."
    }
}

/** A validated signing request: non-secret, fully allocated before the prompt. */
internal class SignRequest(val cbor: ByteArray, val digest: ByteArray, val reviewDigest: ByteArray)

/** What a seed operation does with the decrypted payload. */
internal sealed class SeedJob {
    object Export : SeedJob()

    class Sign(val request: SignRequest) : SeedJob()

    /**
     * Derives the viewing keys for repair. They go to [keep], never into the reply: the operation
     * replies `true`.
     */
    class DeriveViewKeys(val keep: (ByteArray) -> Unit) : SeedJob()
}

/**
 * The single worker path for the seed operations (export, signing and the change-detection repair):
 * decrypt, then hand the plaintext straight to Rust. Admission is checked before decrypting and
 * again before the JNI call.
 */
internal class SeedWorker(
    private val decrypt: (authorized: Any, ciphertext: ByteArray) -> ByteArray,
    private val native: NativeSignerApi,
    private val clock: () -> Long,
    private val failureMessage: (Throwable) -> String,
) {
    fun run(op: Operation, authorized: Any, ciphertext: ByteArray, job: SeedJob): Outcome {
        var plaintext: ByteArray? = null
        return try {
            if (!op.admissible(clock())) throw Interrupted()
            plaintext = decrypt(authorized, ciphertext)
            if (!op.admissible(clock())) throw Interrupted()
            Outcome.Success(
                when (job) {
                    SeedJob.Export -> NativeResults.parts(native.exportAccount(plaintext, 0))
                    is SeedJob.Sign ->
                        NativeResults.signed(
                            native.signBatch(
                                plaintext,
                                job.request.cbor,
                                job.request.digest,
                                job.request.reviewDigest,
                                0,
                            )
                        )
                    is SeedJob.DeriveViewKeys -> {
                        job.keep(NativeResults.viewKeys(native.deriveViewKeys(plaintext, 0)))
                        true
                    }
                }
            )
        } catch (_: Interrupted) {
            Outcome.Interrupted
        } catch (error: Throwable) {
            Outcome.Failure("VAULT_ERROR", failureMessage(error))
        } finally {
            // Fallback: the native call already zeroed it.
            plaintext?.fill(0)
        }
    }
}
