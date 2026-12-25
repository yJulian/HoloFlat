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
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.atomic.AtomicInteger

/** The two passthrough colour cameras through Camera2. */
@Suppress("DEPRECATION") // createCaptureSession with a list is the simplest form that works here
class HeadsetCameras(
    context: Context,
    private val folder: File,
    private val width: Int,
    private val height: Int,
    private val saved: (String) -> Unit,
    private val failed: (String) -> Unit,
) {
    private class Eye(val name: String, val info: JSONObject) {
        val wanted = AtomicInteger(-1)
        var device: CameraDevice? = null
        var reader: ImageReader? = null
    }

    private val manager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    private val worker = HandlerThread("holoflat-camera").apply { start() }
    private val handler = Handler(worker.looper)
    private val eyes = mutableListOf<Eye>()

    @Volatile
    private var closed = false

    @SuppressLint("MissingPermission") // the app asks before it calls startCameras
    fun open() = handler.post {
        try {
            folder.mkdirs()
            for (id in manager.cameraIdList) {
                val c = manager.getCameraCharacteristics(id)
                if (vendorByte(c, "camera_source") != 0) continue
                val name = when (vendorByte(c, "position")) {
                    0 -> "left"
                    1 -> "right"
                    else -> continue
                }
                val eye = Eye(name, describe(c))
                eyes += eye
                Log.i(HoloQuest.TAG, "camera $id $name ${eye.info} timestampSource=" +
                    "${c.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE)} " +
                    "elapsed=${SystemClock.elapsedRealtimeNanos()} mono=${System.nanoTime()}")
                manager.openCamera(id, callback(eye), handler)
            }
            if (eyes.isEmpty()) failed("Keine Kamera gefunden")
        } catch (e: Exception) {
            Log.e(HoloQuest.TAG, "open failed", e)
            failed(e.message ?: e.toString())
        }
    }

    private fun vendorByte(c: CameraCharacteristics, name: String): Int? = try {
        // The documentation declares single bytes, the driver reports byte arrays.
        c.get(CameraCharacteristics.Key("com.meta.extra_metadata.$name", ByteArray::class.java))?.firstOrNull()?.toInt()
    } catch (e: IllegalArgumentException) {
        null
    }

    /** Lens values for the chosen picture size; smaller pictures are centre crops of the sensor. */
    private fun describe(c: CameraCharacteristics): JSONObject {
        val k = requireNotNull(c.get(CameraCharacteristics.LENS_INTRINSIC_CALIBRATION)) { "no intrinsics" }
        val t = requireNotNull(c.get(CameraCharacteristics.LENS_POSE_TRANSLATION)) { "no lens pose" }
        val r = requireNotNull(c.get(CameraCharacteristics.LENS_POSE_ROTATION)) { "no lens pose" }
        val sensor = requireNotNull(c.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE))
        val scale = maxOf(width.toDouble() / sensor.width(), height.toDouble() / sensor.height())
        return JSONObject()
            .put("w", width).put("h", height)
            .put("fx", k[0] * scale).put("fy", k[1] * scale)
            .put("cx", (k[2] - sensor.width() / 2.0) * scale + width / 2.0)
            .put("cy", (k[3] - sensor.height() / 2.0) * scale + height / 2.0)
            .put("lens_pos", JSONArray(t.map { it.toDouble() }))
            .put("lens_rot", JSONArray(r.map { it.toDouble() }))
    }

    private fun callback(eye: Eye) = object : CameraDevice.StateCallback() {
        override fun onOpened(device: CameraDevice) {
            if (closed) return device.close()
            eye.device = device
            val reader = ImageReader.newInstance(width, height, ImageFormat.YUV_420_888, 3)
            eye.reader = reader
            reader.setOnImageAvailableListener({ r ->
                r.acquireLatestImage()?.use { image ->
                    val index = eye.wanted.getAndSet(-1)
                    if (index >= 0) save(eye, index, image)
                }
            }, handler)
            device.createCaptureSession(listOf(reader.surface), object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(session: CameraCaptureSession) {
                    if (closed) return
                    val request = device.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
                    request.addTarget(reader.surface)
                    session.setRepeatingRequest(request.build(), null, handler)
                }

                override fun onConfigureFailed(session: CameraCaptureSession) =
                    failed("Kamera ${eye.name} lässt sich nicht starten")
            }, handler)
        }

        override fun onDisconnected(device: CameraDevice) = device.close()

        override fun onError(device: CameraDevice, error: Int) {
            device.close()
            failed("Kamerafehler $error (${eye.name})")
        }
    }

    fun captureNext(index: Int) = eyes.forEach { it.wanted.set(index) }

    private fun save(eye: Eye, index: Int, image: Image) {
        try {
            val name = "%06d_%s.jpg".format(index, eye.name)
            File(folder, name).outputStream().buffered().use {
                YuvImage(toNv21(image), ImageFormat.NV21, image.width, image.height, null)
                    .compressToJpeg(Rect(0, 0, image.width, image.height), 93, it)
            }
            saved(JSONObject(eye.info.toString()).put("file", "images/$name").put("cam", eye.name)
                .put("t_ns", image.timestamp).put("elapsed", SystemClock.elapsedRealtimeNanos())
                .put("mono", System.nanoTime()).toString())
        } catch (e: Exception) {
            Log.e(HoloQuest.TAG, "save failed", e)
            failed(e.message ?: e.toString())
        }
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
            }
            worker.quitSafely()
        }
    }
}
