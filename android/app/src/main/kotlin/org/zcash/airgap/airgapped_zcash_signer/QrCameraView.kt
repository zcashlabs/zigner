package org.zcash.airgap.airgapped_zcash_signer

import android.content.Context
import android.os.SystemClock
import android.util.Log
import android.util.Size
import android.view.View
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors

internal class QrCameraViewFactory(
    private val activity: MainActivity,
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        QrCameraView(activity, context, MethodChannel(messenger, "$VIEW_TYPE/$viewId"))

    companion object { const val VIEW_TYPE = "org.zcash.zigner/qr_camera" }
}

/**
 * The camera preview plus a QR reader. CameraX feeds grayscale frames to ZXing on a
 * background thread; each newly decoded text goes to Dart as a "code" call.
 * The camera is bound to the activity lifecycle, so it stops when Zigner leaves the screen.
 */
internal class QrCameraView(
    private val activity: MainActivity,
    private val context: Context,
    private val channel: MethodChannel,
) : PlatformView, MethodChannel.MethodCallHandler {
    private val previewView = PreviewView(context).apply {
        // A TextureView, which Flutter can compose; a SurfaceView would draw over Flutter.
        implementationMode = PreviewView.ImplementationMode.COMPATIBLE
        scaleType = PreviewView.ScaleType.FILL_CENTER
    }
    private val main = ContextCompat.getMainExecutor(context)
    private val analysis = Executors.newSingleThreadExecutor()
    private val decoder = QrFrameDecoder()
    private var provider: ProcessCameraProvider? = null
    private var camera: Camera? = null
    @Volatile private var disposed = false

    // Touched only on the analysis thread.
    private var frame = ByteArray(0)
    private var lastText: String? = null
    private val stats = ScanStats()

    init { channel.setMethodCallHandler(this) }

    override fun getView(): View = previewView

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> { start(); result.success(null) }
            "setTorch" -> {
                val camera = camera
                if (camera == null || !camera.cameraInfo.hasFlashUnit()) result.success(false)
                else { camera.cameraControl.enableTorch(call.arguments == true); result.success(true) }
            }
            else -> result.notImplemented()
        }
    }

    private fun start() {
        if (provider != null) return
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            if (disposed) return@addListener
            try {
                val provider = future.get()
                val preview = Preview.Builder().build()
                preview.setSurfaceProvider(previewView.surfaceProvider)
                val reader = ImageAnalysis.Builder()
                    .setResolutionSelector(ResolutionSelector.Builder()
                        .setResolutionStrategy(ResolutionStrategy(ANALYSIS_SIZE,
                            ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER))
                        .build())
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                    .build()
                reader.setAnalyzer(analysis, ::analyze)
                provider.unbindAll()
                val camera = provider.bindToLifecycle(activity, CameraSelector.DEFAULT_BACK_CAMERA, preview, reader)
                this.provider = provider
                this.camera = camera
                channel.invokeMethod("ready", mapOf("torch" to camera.cameraInfo.hasFlashUnit()))
            } catch (_: Exception) {
                channel.invokeMethod("error", "The camera could not start. Close other camera apps and try again.")
            }
        }, main)
    }

    private fun analyze(image: ImageProxy) {
        try {
            if (disposed) return
            val plane = image.planes[0] // Y: one byte per pixel, pixelStride 1.
            val stride = plane.rowStride
            val needed = stride * image.height
            if (frame.size < needed) frame = ByteArray(needed)
            val pixels = plane.buffer.apply { rewind() }
            pixels.get(frame, 0, minOf(pixels.remaining(), needed))
            val started = SystemClock.elapsedRealtimeNanos()
            val text = decoder.decode(frame, stride, image.width, image.height)
            stats.record(SystemClock.elapsedRealtimeNanos() - started, text != null)
            if (text != null && text != lastText) {
                lastText = text
                // The sequence number only ("UR:TYPE/12-9/..." gives "12-9"), never the payload.
                if (DIAGNOSTICS) Log.d(TAG, "read part ${text.split('/').getOrNull(1)} (${text.length} chars)")
                main.execute { if (!disposed) channel.invokeMethod("code", text) }
            }
            if (DIAGNOSTICS) stats.takeReport(image.width, image.height)?.let { report ->
                Log.d(TAG, "stats $report")
                main.execute { if (!disposed) channel.invokeMethod("stats", report) }
            }
        } finally {
            image.close()
        }
    }

    override fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        provider?.unbindAll()
        camera = null
        analysis.shutdown()
    }

    companion object {
        private const val TAG = "ZQR"
        /** Scan diagnostics in debug and profile builds; profile builds show real-world speed. */
        private val DIAGNOSTICS = BuildConfig.BUILD_TYPE != "release"
        /** Enough pixels for a dense animated UR QR at arm's length, small enough to decode quickly. */
        private val ANALYSIS_SIZE = Size(1280, 720)
    }
}

/** Scan diagnostics for debug and profile builds, reported once a second. */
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
        val report = mapOf(
            "resolution" to "${width}x$height",
            "fps" to frames * 1000.0 / elapsed,
            "readRate" to reads.toDouble() / frames,
            "avgMs" to totalNanos / frames / 1e6,
            "maxMs" to maxNanos / 1e6,
        )
        windowStart += elapsed
        frames = 0; reads = 0; totalNanos = 0; maxNanos = 0
        return report
    }
}
