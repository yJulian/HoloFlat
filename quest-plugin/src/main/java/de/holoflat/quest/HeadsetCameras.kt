package de.holoflat.quest

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.util.Size
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs

/** The two passthrough colour cameras through Camera2. */
@Suppress("DEPRECATION") // createCaptureSession with a list is the simplest form that works here
class HeadsetCameras(
    context: Context,
    private val folder: File,
    width: Int,
    height: Int,
    private val saved: (String) -> Unit,
    private val failed: (String) -> Unit,
) {
    /** Everything but `wanted` belongs to the worker thread. */
    private class Eye(val name: String, val c: CameraCharacteristics) {
        val wanted = AtomicInteger(-1)
        var info = JSONObject()
        var device: CameraDevice? = null
        var reader: ImageReader? = null
        /** How the latest pictures were taken, oldest first. */
        val shots = ArrayDeque<Shot>()
        /** Photos on the storage that wait for their shot, by time stamp. */
        val waiting = LinkedHashMap<Long, JSONObject>()
    }

    /** What the driver tells about one picture, null where it says nothing. */
    private class Shot(result: CaptureResult) {
        val t = result.get(CaptureResult.SENSOR_TIMESTAMP)
        val exposure = result.get(CaptureResult.SENSOR_EXPOSURE_TIME)
        val iso = result.get(CaptureResult.SENSOR_SENSITIVITY)
        val skew = result.get(CaptureResult.SENSOR_ROLLING_SHUTTER_SKEW)

        fun belongsTo(time: Long) = t != null && abs(t - time) < 1_000_000

        fun addTo(photo: JSONObject): JSONObject = photo // putOpt leaves out what is null
            .putOpt("exposure_ns", exposure).putOpt("iso", iso).putOpt("skew_ns", skew)
    }

    private val wish = Size(width, height)
    private val manager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    private val worker = HandlerThread("holoflat-camera").apply { start() }
    private val handler = Handler(worker.looper)
    private val eyes = mutableListOf<Eye>()

    @Volatile
    private var closed = false

    @SuppressLint("MissingPermission") // the app asks before it calls startCameras
    fun open() = handler.post {
        guarded("open") {
            folder.mkdirs()
            for (id in manager.cameraIdList) {
                val c = manager.getCameraCharacteristics(id)
                if (vendorByte(c, "camera_source") != 0) continue
                val name = when (vendorByte(c, "position")) {
                    0 -> "left"
                    1 -> "right"
                    else -> continue
                }
                if (reported.add(id)) report(id, name, c)
                val eye = Eye(name, c)
                eyes += eye
                manager.openCamera(id, callback(eye), handler)
            }
            if (eyes.isEmpty()) failed("No camera found")
        }
    }

    /** Camera calls throw when the headset takes the camera away; that must not end the app. */
    private inline fun guarded(what: String, block: () -> Unit) = try {
        block()
    } catch (e: Exception) {
        Log.e(HoloQuest.TAG, "$what failed", e)
        if (!closed) failed(e.message ?: e.toString())
        Unit
    }

    private fun vendorByte(c: CameraCharacteristics, name: String): Int? = try {
        // The documentation declares single bytes, the driver reports byte arrays.
        c.get(CameraCharacteristics.Key("com.meta.extra_metadata.$name", ByteArray::class.java))?.firstOrNull()?.toInt()
    } catch (e: IllegalArgumentException) {
        null
    }

    private fun offered(c: CameraCharacteristics): List<Size> =
        c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?.getOutputSizes(ImageFormat.YUV_420_888)?.toList().orEmpty()

    /** The documentation leaves most of this open, so the log tells what the headset really offers. */
    private fun report(id: String, name: String, c: CameraCharacteristics) {
        val lines = listOf(
            "sizes ${offered(c)}",
            "sensor ${c.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)}" +
                " active ${c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)}",
            "fps ${c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)?.toList()}",
            "awb lock ${c.get(CameraCharacteristics.CONTROL_AWB_LOCK_AVAILABLE)}" +
                " ae lock ${c.get(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE)}" +
                " exposure ${c.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)}",
            "distortion ${c.get(CameraCharacteristics.LENS_DISTORTION)?.toList()}",
            "timestampSource ${c.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE)}" +
                " elapsed ${SystemClock.elapsedRealtimeNanos()} mono ${System.nanoTime()}",
            "request keys ${c.availableCaptureRequestKeys.map { it.name }}",
            "result keys ${c.availableCaptureResultKeys.map { it.name }}",
        )
        // A log line ends after about 4000 characters.
        lines.flatMap { it.chunked(3500) }.forEach { Log.i(HoloQuest.TAG, "camera $id $name $it") }
    }

    private fun sensor(c: CameraCharacteristics): Rect =
        requireNotNull(c.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)) { "no sensor size" }

    /** The lens values are given for the sensor. If that is smaller than the picture, nobody knows
     *  how the two relate, and wrong lens values cost far more than the extra pixels gain. */
    private fun choose(c: CameraCharacteristics): Size {
        val s = sensor(c)
        val certain = s.width() >= wish.width && s.height() >= wish.height
        return if (certain && wish in offered(c)) wish else SAFE
    }

    /** Lens values for the chosen picture size; smaller pictures are centre crops of the sensor. */
    private fun describe(c: CameraCharacteristics, size: Size): JSONObject {
        val k = requireNotNull(c.get(CameraCharacteristics.LENS_INTRINSIC_CALIBRATION)) { "no intrinsics" }
        val t = requireNotNull(c.get(CameraCharacteristics.LENS_POSE_TRANSLATION)) { "no lens pose" }
        val r = requireNotNull(c.get(CameraCharacteristics.LENS_POSE_ROTATION)) { "no lens pose" }
        val s = sensor(c)
        val scale = maxOf(size.width.toDouble() / s.width(), size.height.toDouble() / s.height())
        return JSONObject()
            .put("w", size.width).put("h", size.height)
            .put("fx", k[0] * scale).put("fy", k[1] * scale)
            .put("cx", (k[2] - s.width() / 2.0) * scale + size.width / 2.0)
            .put("cy", (k[3] - s.height() / 2.0) * scale + size.height / 2.0)
            .put("lens_pos", JSONArray(t.map { it.toDouble() }))
            .put("lens_rot", JSONArray(r.map { it.toDouble() }))
            .putOpt("distortion", c.get(CameraCharacteristics.LENS_DISTORTION)?.let { d -> JSONArray(d.map { it.toDouble() }) })
    }

    private fun callback(eye: Eye) = object : CameraDevice.StateCallback() {
        override fun onOpened(device: CameraDevice) {
            if (closed) return device.close()
            eye.device = device
            guarded("start") { start(eye, device, choose(eye.c)) }
        }

        override fun onDisconnected(device: CameraDevice) = device.close()

        override fun onError(device: CameraDevice, error: Int) {
            device.close()
            failed("Camera error $error (${eye.name})")
        }
    }

    private fun start(eye: Eye, device: CameraDevice, size: Size) {
        eye.info = describe(eye.c, size)
        Log.i(HoloQuest.TAG, "camera ${eye.name} takes $size: ${eye.info}")
        val reader = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 3)
        eye.reader?.close()
        eye.reader = reader
        reader.setOnImageAvailableListener({ r ->
            r.acquireLatestImage()?.use { image ->
                val index = eye.wanted.getAndSet(-1)
                if (index >= 0) save(eye, index, image)
            }
        }, handler)
        device.createCaptureSession(listOf(reader.surface), object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(session: CameraCaptureSession) {
                if (!closed) guarded("request") { run(eye, session, reader) }
            }

            override fun onConfigureFailed(session: CameraCaptureSession) {
                if (closed) return
                // Two large pictures at once may be too much for it.
                if (size != SAFE) guarded("start") { start(eye, device, SAFE) }
                else failed("Cannot start the ${eye.name} camera")
            }
        }, handler)
    }

    private fun run(eye: Eye, session: CameraCaptureSession, reader: ImageReader) {
        val request = session.device.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
        request.addTarget(reader.surface)
        // No picture is exposed longer than the lowest rate allows, and short means sharp.
        val rate = CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE
        val best = eye.c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
            ?.maxWithOrNull(compareBy({ it.lower }, { it.upper }))
        if (best != null && best.lower > (request.get(rate)?.lower ?: 0)) request.set(rate, best)
        Log.i(HoloQuest.TAG, "camera ${eye.name} runs at ${request.get(rate)}")
        val results = object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(s: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) =
                remember(eye, Shot(result))
        }
        session.setRepeatingRequest(request.build(), results, handler)

        // The colour of the light is the same in the whole room, but the automatic follows whatever
        // fills the picture. Brightness stays automatic, because of windows and dark corners.
        if (eye.c.get(CameraCharacteristics.CONTROL_AWB_LOCK_AVAILABLE) != true) return
        handler.postDelayed({
            if (!closed) try {
                request.set(CaptureRequest.CONTROL_AWB_LOCK, true)
                session.setRepeatingRequest(request.build(), results, handler)
            } catch (e: Exception) {
                Log.w(HoloQuest.TAG, "white balance stays automatic", e)
            }
        }, SETTLE_MS)
    }

    fun captureNext(index: Int) = eyes.forEach { it.wanted.set(index) }

    private fun save(eye: Eye, index: Int, image: Image) {
        val name = "%06d_%s.jpg".format(index, eye.name)
        val file = File(folder, name)
        try {
            file.outputStream().buffered().use {
                val yuv = YuvImage(toNv21(image), ImageFormat.NV21, image.width, image.height, null)
                check(yuv.compressToJpeg(Rect(0, 0, image.width, image.height), 95, it)) { "cannot write $name" }
            }
            deliver(eye, image.timestamp, JSONObject(eye.info.toString()).put("file", "images/$name")
                .put("cam", eye.name).put("t_ns", image.timestamp)
                .put("elapsed", SystemClock.elapsedRealtimeNanos()).put("mono", System.nanoTime()))
        } catch (e: Exception) {
            file.delete()
            Log.e(HoloQuest.TAG, "save failed", e)
            failed(e.message ?: e.toString())
        }
    }

    /** The picture and the values it was taken with arrive separately, in any order. */
    private fun deliver(eye: Eye, t: Long, photo: JSONObject) {
        val shot = eye.shots.firstOrNull { it.belongsTo(t) }
        // A driver that has not reported anything so far is not worth waiting for.
        if (shot != null || eye.shots.isEmpty()) return saved((shot?.addTo(photo) ?: photo).toString())
        eye.waiting[t] = photo
        handler.postDelayed({ eye.waiting.remove(t)?.let { saved(it.toString()) } }, PATIENCE_MS)
    }

    private fun remember(eye: Eye, shot: Shot) {
        eye.shots.addLast(shot)
        if (eye.shots.size > 60) eye.shots.removeFirst()
        val t = eye.waiting.keys.firstOrNull { shot.belongsTo(it) } ?: return
        eye.waiting.remove(t)?.let { saved(shot.addTo(it).toString()) }
    }

    private fun toNv21(image: Image): ByteArray {
        val (w, h) = image.width to image.height
        val out = ByteArray(w * h * 3 / 2)
        val y = image.planes[0]
        for (row in 0 until h) {
            y.buffer.position(row * y.rowStride)
            y.buffer.get(out, row * w, w)
        }
        val (u, v) = image.planes[1] to image.planes[2]
        var at = w * h
        for (row in 0 until h / 2) {
            for (col in 0 until w / 2) {
                out[at++] = v.buffer.get(row * v.rowStride + col * v.pixelStride)
                out[at++] = u.buffer.get(row * u.rowStride + col * u.pixelStride)
            }
        }
        return out
    }

    fun close() {
        closed = true
        handler.post {
            eyes.forEach {
                it.device?.close()
                it.reader?.close()
                // Nothing more will arrive for these.
                it.waiting.values.forEach { photo -> saved(photo.toString()) }
                it.waiting.clear()
            }
            worker.quitSafely()
        }
    }

    private companion object {
        /** Offered by every headset with camera access and known to fit its lens values. */
        val SAFE = Size(1280, 1280)
        const val SETTLE_MS = 1000L
        /** Longest wait for the values a photo was taken with. */
        const val PATIENCE_MS = 200L
        /** Cameras whose abilities are already in the log. */
        val reported = mutableSetOf<String>()
    }
}
