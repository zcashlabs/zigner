package org.zcash.airgap.airgapped_zcash_signer

import android.content.Context
import android.os.SystemClock
import android.util.Log
import android.util.Size
import android.view.View
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Observer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

internal class QrCameraViewFactory(
    private val activity: MainActivity,
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        QrCameraView(activity, context, MethodChannel(messenger, "$VIEW_TYPE/$viewId"))

    companion object {
        const val VIEW_TYPE = "org.zcash.zigner/qr_camera"
    }
}

/**
 * The camera preview plus a QR reader. CameraX feeds grayscale frames to ZXing on a background
 * thread; each newly decoded text goes to Dart as a "code" call. The camera is bound to the
 * activity lifecycle, so it stops when Zigner leaves the screen. Camera problems go to Dart as
 * "issue" (a message, or null once the camera works again) and "error" (the camera cannot start).
 */
internal class QrCameraView(
    private val activity: MainActivity,
    private val context: Context,
    private val channel: MethodChannel,
) : PlatformView, MethodChannel.MethodCallHandler {
    private val previewView =
        PreviewView(context).apply {
            // A TextureView, which Flutter can compose; a SurfaceView would draw over Flutter.
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
    private val main = ContextCompat.getMainExecutor(context)
    private val analysis = Executors.newSingleThreadExecutor()
    private val decoder = QrFrameDecoder()
    private var starting = false
    private var provider: ProcessCameraProvider? = null
    private var preview: Preview? = null
    private var reader: ImageAnalysis? = null
    private var camera: Camera? = null
    private var issue: String? = null
    private val stateObserver =
        Observer<CameraState> { state ->
            val error = state.error
            val problem = error?.let { problemFor(it.code) }
            if (problem != null && error.type == CameraState.ErrorType.CRITICAL) fail(problem)
            else report(problem)
        }
    @Volatile private var disposed = false

    // Touched only on the analysis thread.
    private var frame = ByteArray(0)
    private var lastText: String? = null
    private val stats = if (DIAGNOSTICS) ScanStats() else null
    private val codeInFlight = AtomicBoolean(false)
    private var nextAnalysisNanos = 0L

    init {
        channel.setMethodCallHandler(this)
    }

    override fun getView(): View = previewView

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                start()
                result.success(null)
            }
            "setTorch" -> {
                val camera = camera
                if (camera == null || !camera.cameraInfo.hasFlashUnit()) {
                    result.success(false)
                    return
                }
                val applied = camera.cameraControl.enableTorch(call.arguments == true)
                applied.addListener(
                    {
                        // Fails if the camera closes first; the button must then keep its old
                        // state.
                        result.success(runCatching { applied.get() }.isSuccess)
                    },
                    main,
                )
            }
            else -> result.notImplemented()
        }
    }

    private fun start() {
        if (starting || provider != null || disposed) return
        starting = true
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener(
            {
                starting = false
                if (disposed) return@addListener
                try {
                    val provider = future.get()
                    // A device without a rear camera can still scan with the front one.
                    val selector =
                        listOf(
                                CameraSelector.DEFAULT_BACK_CAMERA,
                                CameraSelector.DEFAULT_FRONT_CAMERA,
                            )
                            .firstOrNull { provider.hasCamera(it) }
                    if (selector == null) {
                        fail("This device has no camera Zigner can use.")
                        return@addListener
                    }
                    // Preview and analysis share one aspect ratio, so the centred square that is
                    // decoded covers the same field of view as the square viewfinder shows.
                    val preview =
                        Preview.Builder()
                            .setResolutionSelector(
                                ResolutionSelector.Builder()
                                    .setAspectRatioStrategy(
                                        AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY
                                    )
                                    .build()
                            )
                            .build()
                    preview.setSurfaceProvider(previewView.surfaceProvider)
                    val reader =
                        ImageAnalysis.Builder()
                            .setResolutionSelector(
                                ResolutionSelector.Builder()
                                    .setAspectRatioStrategy(
                                        AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY
                                    )
                                    .setResolutionStrategy(
                                        ResolutionStrategy(
                                            ANALYSIS_SIZE,
                                            ResolutionStrategy
                                                .FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                                        )
                                    )
                                    .build()
                            )
                            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                            .build()
                    reader.setAnalyzer(analysis, ::analyze)
                    val camera = provider.bindToLifecycle(activity, selector, preview, reader)
                    this.provider = provider
                    this.preview = preview
                    this.reader = reader
                    this.camera = camera
                    // Opening the camera can still fail later: it may be in use or disabled.
                    camera.cameraInfo.cameraState.observe(activity, stateObserver)
                    channel.invokeMethod(
                        "ready",
                        mapOf("torch" to camera.cameraInfo.hasFlashUnit()),
                    )
                } catch (_: Exception) {
                    fail("The camera could not start.")
                }
            },
            main,
        )
    }

    /** A problem CameraX may recover from: shown over the preview until the camera works again. */
    private fun report(message: String?) {
        if (disposed || message == issue) return
        issue = message
        channel.invokeMethod("issue", message)
    }

    /** The camera cannot continue: Dart replaces this view with the message and "Try again". */
    private fun fail(message: String) {
        if (!disposed) channel.invokeMethod("error", message)
    }

    private fun analyze(image: ImageProxy) {
        try {
            val started = SystemClock.elapsedRealtimeNanos()
            if (disposed || codeInFlight.get() || started < nextAnalysisNanos) return
            nextAnalysisNanos = started + ANALYSIS_INTERVAL_NANOS
            val plane = image.planes.firstOrNull() ?: return
            if (plane.pixelStride != 1) return
            val width = image.width
            val height = image.height
            frame = copyLumaPlane(plane.buffer, plane.rowStride, width, height, frame) ?: return
            val text = decoder.decode(frame, plane.rowStride, width, height, centerSquare = true)
            if (text != null && text != lastText && text.length <= MAX_QR_TEXT_CHARS) {
                lastText = text
                deliverCode(text)
            }
            stats?.record(SystemClock.elapsedRealtimeNanos() - started, text != null)
            stats?.takeReport(width, height)?.let { report ->
                Log.d(TAG, "stats $report")
                main.execute { if (!disposed) channel.invokeMethod("stats", report) }
            }
        } catch (_: Exception) {
            // CameraX does not catch analyzer exceptions; skip the frame instead of crashing.
        } finally {
            image.close()
        }
    }

    private fun deliverCode(text: String) {
        check(codeInFlight.compareAndSet(false, true))
        if (DIAGNOSTICS) Log.d(TAG, "read ${partLabel(text)}")
        main.execute {
            if (disposed) {
                codeInFlight.set(false)
                return@execute
            }
            try {
                channel.invokeMethod(
                    "code",
                    text,
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            codeInFlight.set(false)
                        }

                        override fun error(code: String, message: String?, details: Any?) {
                            codeInFlight.set(false)
                        }

                        override fun notImplemented() {
                            codeInFlight.set(false)
                        }
                    },
                )
            } catch (_: Exception) {
                codeInFlight.set(false)
            }
        }
    }

    override fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        camera?.cameraInfo?.cameraState?.removeObserver(stateObserver)
        reader?.clearAnalyzer()
        // Unbind only this view's use cases: the camera provider is shared by the process.
        val useCases = listOfNotNull(preview, reader).toTypedArray()
        if (useCases.isNotEmpty()) provider?.unbind(*useCases)
        camera = null
        analysis.shutdown()
    }

    companion object {
        private const val TAG = "ZQR"
        private val DIAGNOSTICS = BuildConfig.DEBUG
        /**
         * 4:3, like the preview. Enough pixels for a dense animated UR QR at arm's length (the
         * centred 960x960 square is decoded), small enough to decode in about 20 ms.
         */
        private val ANALYSIS_SIZE = Size(1280, 960)
        private const val ANALYSIS_INTERVAL_NANOS = 66_000_000L
        private val SEQUENCE = Regex("\\d+-\\d+")

        /** The message for a CameraX camera error code; critical errors end the session. */
        internal fun problemFor(code: Int): String =
            when (code) {
                CameraState.ERROR_CAMERA_IN_USE,
                CameraState.ERROR_MAX_CAMERAS_IN_USE ->
                    "Another app is using the camera. Close it to scan."
                CameraState.ERROR_CAMERA_DISABLED ->
                    "The camera is turned off on this device, for example by a device policy or a privacy setting."
                CameraState.ERROR_OTHER_RECOVERABLE_ERROR -> "The camera stopped. Retrying…"
                else -> "The camera stopped working."
            }

        /**
         * What diagnostics may log about a read: the part number of a multi-part UR
         * ("UR:TYPE/12-9/..." gives "part 12-9"), otherwise only the length. Never the payload.
         */
        internal fun partLabel(text: String): String {
            val sequence = text.split('/').getOrNull(1)
            return if (
                sequence != null &&
                    text.startsWith("UR:", ignoreCase = true) &&
                    SEQUENCE.matches(sequence)
            ) {
                "part $sequence (${text.length} chars)"
            } else {
                "a code (${text.length} chars)"
            }
        }
    }
}

/** Scan diagnostics for debug builds, reported once a second. */
private class ScanStats {
    private var windowStart = SystemClock.elapsedRealtime()
    private var frames = 0
    private var reads = 0
    private var totalNanos = 0L
    private var maxNanos = 0L

    fun record(nanos: Long, read: Boolean) {
        frames++
        if (read) reads++
        totalNanos += nanos
        maxNanos = maxOf(maxNanos, nanos)
    }

    fun takeReport(width: Int, height: Int): Map<String, Any>? {
        val elapsed = SystemClock.elapsedRealtime() - windowStart
        if (elapsed < 1000 || frames == 0) return null
        val report =
            mapOf(
                "resolution" to "${width}x$height",
                "fps" to frames * 1000.0 / elapsed,
                "readRate" to reads.toDouble() / frames,
                "avgMs" to totalNanos / frames / 1e6,
                "maxMs" to maxNanos / 1e6,
            )
        windowStart += elapsed
        frames = 0
        reads = 0
        totalNanos = 0
        maxNanos = 0
        return report
    }
}
