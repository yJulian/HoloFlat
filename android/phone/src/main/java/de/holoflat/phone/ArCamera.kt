package de.holoflat.phone

import android.app.Activity
import android.media.Image
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.util.Log
import android.util.Size
import com.google.ar.core.Camera
import com.google.ar.core.CameraIntrinsics
import com.google.ar.core.Config
import com.google.ar.core.Frame
import com.google.ar.core.ImageMetadata
import com.google.ar.core.Plane
import com.google.ar.core.Pose
import com.google.ar.core.Session
import com.google.ar.core.TrackingFailureReason
import com.google.ar.core.TrackingState
import com.google.ar.core.exceptions.MetadataNotFoundException
import com.google.ar.core.exceptions.NotYetAvailableException
import de.holoflat.shared.Nv21
import org.godotengine.godot.Dictionary
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import kotlin.math.abs

/** The camera of the phone through ARCore, which also tells where the phone is and how far away things are. Everything
 *  runs on a thread of its own, as ARCore wants an OpenGL context and Godot needs its own for itself. Poses are in the world
 *  of ARCore: metres, +Y up, and cameras look along -Z, as in docs/FORMAT.md. */
class ArCamera(
    private val host: Activity,
    private val folder: File,
    private val photoSaved: (String) -> Unit,
    private val depthSaved: (String) -> Unit,
    private val failed: (String) -> Unit,
) {
    /** Where the phone was when a picture was taken. Depth maps come later than the picture they belong to. */
    private class Moment(val t: Long, val pose: Pose, val lens: FloatArray)

    private val photo = AtomicInteger(-1)
    private val depth = AtomicInteger(-1)
    private val latest = AtomicReference<Dictionary?>()
    private val moments = ArrayDeque<Moment>()
    private val storage = Executors.newSingleThreadExecutor()
    private var lastDepth = 0L
    private var turn = 0

    @Volatile
    var paused = false

    @Volatile
    private var closed = false
    private val wrong = mutableSetOf<Size>()

    init {
        thread(name = "holoflat-arcore") {
            try {
                run()
            } catch (e: Throwable) { // also errors of the native library must not end the app
                Log.e(TAG, "ARCore failed", e)
                if (!closed) failed(e.message ?: e.toString())
            }
            storage.shutdown()
        }
    }

    fun captureNext(index: Int) {
        depth.set(index)
        photo.set(index)
    }

    fun takeFrame(): Dictionary? = latest.getAndSet(null)

    /** Pictures that are on their way are still delivered. */
    fun close() {
        closed = true
    }

    private fun run() {
        File(folder, "images").mkdirs()
        File(folder, "depth").mkdirs()
        val gl = Offscreen()
        try {
            val session = Session(host)
            try {
                configure(session)
                session.setCameraTextureName(gl.texture)
                loop(session)
            } finally {
                session.close()
            }
        } finally {
            gl.close()
        }
    }

    private fun configure(session: Session) {
        // The largest pictures, and of these the ones at 30 per second, which every phone keeps up with.
        val all = session.supportedCameraConfigs
        session.cameraConfig = all.filter { it.imageSize !in wrong }.ifEmpty { error("This camera delivers other pictures than it says") }.maxWith(
            compareBy({ it.imageSize.width * it.imageSize.height }, { -abs(it.fpsRange.upper - 30) }))
        val c = Config(session)
        c.focusMode = Config.FocusMode.FIXED // the lens values would change with every other focus
        c.planeFindingMode = Config.PlaneFindingMode.HORIZONTAL
        c.lightEstimationMode = Config.LightEstimationMode.DISABLED
        c.updateMode = Config.UpdateMode.BLOCKING
        if (session.isDepthModeSupported(Config.DepthMode.RAW_DEPTH_ONLY)) c.depthMode = Config.DepthMode.RAW_DEPTH_ONLY
        session.configure(c)
        Log.i(TAG, "pictures ${session.cameraConfig.imageSize}, ${session.cameraConfig.fpsRange} fps, depth ${c.depthMode}")
    }

    private fun loop(session: Session) {
        var running = false
        while (!closed) {
            if (paused) {
                // Android takes the camera away from apps that cannot be seen.
                if (running) session.pause()
                running = false
                Thread.sleep(50)
                continue
            }
            if (!running) session.resume()
            running = true
            @Suppress("DEPRECATION") // its successor needs Android 11
            val display = host.windowManager.defaultDisplay
            session.setDisplayGeometry(display.rotation, 1, 1)
            val frame = session.update()
            if (frame.timestamp == 0L || frame.timestamp == moments.lastOrNull()?.t) continue
            if (!look(session, frame)) {
                Log.w(TAG, "the pictures are not ${session.cameraConfig.imageSize}")
                wrong.add(session.cameraConfig.imageSize)
                session.pause()
                running = false
                configure(session)
            }
        }
        if (running) session.pause()
    }

    /** False if the picture has not the size that was chosen. Then the lens values do not belong to it. */
    private fun look(session: Session, frame: Frame): Boolean {
        val camera = frame.camera
        val tracking = camera.trackingState == TrackingState.TRACKING
        if (tracking) {
            moments.addLast(Moment(frame.timestamp, camera.pose, values(camera.textureIntrinsics)))
            if (moments.size > 90) moments.removeFirst()
        }
        ifThere { frame.acquireCameraImage() }?.use { image ->
            val size = camera.imageIntrinsics.imageDimensions
            if (image.width != size[0] || image.height != size[1]) return false
            show(session, frame, camera, image, tracking)
            if (tracking && photo.get() >= 0) savePhoto(photo.getAndSet(-1), frame, camera, Nv21.of(image))
        }
        if (tracking && depth.get() >= 0) saveDepth(frame)
        return true
    }

    /** For takeFrame(). `y` and `uv` are the picture, made small, `lens` belongs to the large one (w, h, fx, fy, cx, cy). `pose`
     *  is the one of the picture as it lies in the storage, `view` the same turned the way the screen is held: position
     *  and quaternion. */
    private fun show(session: Session, frame: Frame, camera: Camera, image: Image, tracking: Boolean) {
        val step = (image.width + PREVIEW - 1) / PREVIEW
        val d = Dictionary()
        d["t_ns"] = frame.timestamp
        d["tracking"] = tracking
        d["problem"] = when (camera.trackingFailureReason) {
            TrackingFailureReason.INSUFFICIENT_LIGHT -> "It is too dark here"
            TrackingFailureReason.EXCESSIVE_MOTION -> "Too fast"
            TrackingFailureReason.INSUFFICIENT_FEATURES -> "Point the phone at something with more details"
            TrackingFailureReason.CAMERA_UNAVAILABLE -> "Another app uses the camera"
            else -> ""
        }
        d["lens"] = values(camera.imageIntrinsics)
        d["pose"] = numbers(camera.pose)
        d["view"] = numbers(camera.displayOrientedPose)
        floorBelow(session, camera.pose.ty())?.let { d["floor"] = it }
        d["w"] = image.width / step
        d["h"] = image.height / step
        d["y"] = thin(image.planes[0], image.width / step, image.height / step, step)
        d["u"] = thin(image.planes[1], image.width / step / 2, image.height / step / 2, step)
        d["v"] = thin(image.planes[2], image.width / step / 2, image.height / step / 2, step)
        latest.set(d)
    }

    private fun thin(plane: Image.Plane, w: Int, h: Int, step: Int): ByteArray {
        val out = ByteArray(w * h)
        val buffer = plane.buffer // ARCore makes a new one each time, which starts from the beginning
        val row = ByteArray(((w - 1) * step) * plane.pixelStride + 1)
        for (y in 0 until h) {
            buffer.position(y * step * plane.rowStride)
            buffer.get(row)
            val hop = step * plane.pixelStride
            for (x in 0 until w) out[y * w + x] = row[x * hop]
        }
        return out
    }

    /** The height of the floor, null until ARCore has found one. Tables are planes as well, so the lowest counts. */
    private fun floorBelow(session: Session, eye: Float): Float? = session.getAllTrackables(Plane::class.java)
        .filter {
            it.type == Plane.Type.HORIZONTAL_UPWARD_FACING && it.trackingState == TrackingState.TRACKING &&
                it.subsumedBy == null && it.extentX * it.extentZ > 0.3f && it.centerPose.ty() < eye - 0.5f
        }
        .minOfOrNull { it.centerPose.ty() }

    private fun savePhoto(number: Int, frame: Frame, camera: Camera, picture: Nv21) {
        // Turned so that up is up, whichever way the phone is held. Looking straight down tells nothing, then it stays.
        val up = camera.pose.extractRotation().inverse().rotateVector(floatArrayOf(0f, 1f, 0f))
        if (maxOf(abs(up[0]), abs(up[1])) > 0.3f) {
            turn = if (abs(up[1]) >= abs(up[0])) (if (up[1] > 0) 0 else 180) else if (up[0] > 0) 270 else 90
        }
        val (degrees, name) = turn to "images/%06d_phone.jpg".format(number)
        val m = JSONObject().put("file", name).put("t_ns", frame.timestamp).put("turn", degrees)
            .put("lens", array(values(camera.imageIntrinsics))).put("pose", array(numbers(camera.pose)))
        ifThere { frame.imageMetadata }?.let { about ->
            fun tell(key: String, read: () -> Number) = try { m.put(key, read()) } catch (e: MetadataNotFoundException) { null }
            tell("exposure_ns") { about.getLong(ImageMetadata.SENSOR_EXPOSURE_TIME) }
            tell("iso") { about.getInt(ImageMetadata.SENSOR_SENSITIVITY) }
            tell("skew_ns") { about.getLong(ImageMetadata.SENSOR_ROLLING_SHUTTER_SKEW) }
        }
        store(File(folder, name)) {
            picture.turned(degrees).save(it)
            photoSaved(m.toString())
        }
    }

    /** Only what ARCore is sure of, and only with the pose of the moment it was measured. */
    private fun saveDepth(frame: Frame) {
        ifThere { frame.acquireRawDepthImage16Bits() }?.use { map ->
            val at = moments.firstOrNull { it.t == map.timestamp }
            if (at == null || map.timestamp == lastDepth) return // an old one, the next may fit
            ifThere { frame.acquireRawDepthConfidenceImage() }?.use { sure ->
                lastDepth = map.timestamp
                val number = depth.getAndSet(-1)
                val (w, h) = map.width to map.height
                val out = ByteBuffer.allocate(w * h * 2).order(ByteOrder.LITTLE_ENDIAN)
                val (p, q) = map.planes[0] to sure.planes[0]
                val (millimetres, sureness) = p.buffer.order(ByteOrder.nativeOrder()) to q.buffer
                for (y in 0 until h) for (x in 0 until w) {
                    val good = (sureness.get(y * q.rowStride + x * q.pixelStride).toInt() and 255) >= SURE
                    out.putShort(if (good) millimetres.getShort(y * p.rowStride + x * p.pixelStride) else 0)
                }
                val (lw, lh, fx, fy, cx) = at.lens
                val cy = at.lens[5]
                val name = "depth/%06d.bin".format(number)
                val m = JSONObject().put("file", name).put("t_ns", at.t).put("w", w).put("h", h)
                    .put("tan", array(floatArrayOf(-cx / fx, (lw - cx) / fx, cy / fy, (cy - lh) / fy)))
                    .put("pose", array(numbers(at.pose)))
                store(File(folder, name)) {
                    it.writeBytes(out.array())
                    depthSaved(m.toString())
                }
            }
        }
    }

    private fun store(file: File, write: (File) -> Unit) = storage.execute {
        try {
            write(file)
        } catch (e: Exception) {
            file.delete()
            Log.e(TAG, "cannot write ${file.name}", e)
            failed(e.message ?: e.toString())
        }
    }

    private inline fun <T> ifThere(get: () -> T): T? = try {
        get()
    } catch (e: NotYetAvailableException) {
        null
    } catch (e: IllegalStateException) { // this phone has no depth
        null
    }

    private fun values(c: CameraIntrinsics): FloatArray {
        val (size, f, p) = Triple(c.imageDimensions, c.focalLength, c.principalPoint)
        return floatArrayOf(size[0].toFloat(), size[1].toFloat(), f[0], f[1], p[0], p[1])
    }

    private fun numbers(p: Pose) = floatArrayOf(p.tx(), p.ty(), p.tz(), p.qx(), p.qy(), p.qz(), p.qw())

    private fun array(values: FloatArray) = JSONArray(values.map { it.toDouble() })

    /** ARCore writes every picture into a texture as well, so it does not work without OpenGL. */
    private class Offscreen {
        private val display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        private val context: android.opengl.EGLContext
        private val surface: android.opengl.EGLSurface
        val texture: Int

        init {
            val version = IntArray(2)
            check(EGL14.eglInitialize(display, version, 0, version, 1)) { "no OpenGL" }
            val configs = arrayOfNulls<EGLConfig>(1)
            EGL14.eglChooseConfig(display, intArrayOf(EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT, EGL14.EGL_NONE), 0, configs, 0, 1, IntArray(1), 0)
            context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
                intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
            surface = EGL14.eglCreatePbufferSurface(display, configs[0],
                intArrayOf(EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE), 0)
            check(EGL14.eglMakeCurrent(display, surface, surface, context)) { "no OpenGL context" }
            val made = IntArray(1)
            GLES20.glGenTextures(1, made, 0)
            GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, made[0])
            texture = made[0]
        }

        /** Not eglTerminate(): the display is the one Godot draws on. */
        fun close() {
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            EGL14.eglDestroySurface(display, surface)
            EGL14.eglDestroyContext(display, context)
        }
    }

    private companion object {
        const val TAG = "HoloPhone"
        const val PREVIEW = 960 // most pixels across
        const val SURE = 128 // of 255
    }
}
