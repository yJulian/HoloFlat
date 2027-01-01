package de.holoflat.phone

import android.content.Intent
import com.google.ar.core.ArCoreApk
import com.google.ar.core.ArCoreApk.Availability
import de.holoflat.shared.FilePicker
import org.godotengine.godot.Dictionary
import org.godotengine.godot.Godot
import org.godotengine.godot.plugin.GodotPlugin
import org.godotengine.godot.plugin.SignalInfo
import org.godotengine.godot.plugin.UsedByGodot
import java.io.File

/** What Godot cannot do on its own: the camera together with where the phone is (ARCore), and the file picker. */
class HoloPhone(godot: Godot) : GodotPlugin(godot) {
    private var camera: ArCamera? = null
    private val picker = FilePicker({ emitSignal("file_picked", it) }, { emitSignal("file_failed", it) })

    override fun getPluginName() = "HoloPhone"

    override fun getPluginSignals() = setOf(
        SignalInfo("file_picked", String::class.java),
        SignalInfo("file_failed", String::class.java),
        SignalInfo("image_saved", String::class.java),
        SignalInfo("depth_saved", String::class.java),
        SignalInfo("camera_failed", String::class.java),
    )

    @UsedByGodot
    fun pickFile() {
        picker.show(activity ?: return)
    }

    override fun onMainActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        picker.onResult(activity ?: return, requestCode, resultCode, data)
    }

    /** Whether this phone can record: "ready", "install" if Google Play Services for AR are missing or too old, "no", or
     *  "wait", as it may have to ask the internet first. */
    @UsedByGodot
    fun canRecord(): String {
        val a = ArCoreApk.getInstance().checkAvailability(activity ?: return "no")
        return when {
            a == Availability.SUPPORTED_INSTALLED -> "ready"
            a.isSupported -> "install"
            a.isTransient -> "wait"
            else -> "no" // also without internet, when nobody has asked before
        }
    }

    /** Opens the store. The app goes to the background meanwhile. */
    @UsedByGodot
    fun install() {
        val host = activity ?: return
        host.runOnUiThread {
            try {
                ArCoreApk.getInstance().requestInstall(host, true)
            } catch (e: Exception) {
                emitSignal("camera_failed", "Google Play Services for AR were not installed.")
            }
        }
    }

    /** Photos and depth maps are only stored after captureNext(), everything else is in takeFrame(). */
    @UsedByGodot
    fun startCamera(folder: String) {
        val host = activity ?: return
        camera?.close()
        camera = ArCamera(host, File(folder),
            { emitSignal("image_saved", it) }, { emitSignal("depth_saved", it) }, { emitSignal("camera_failed", it) })
    }

    @UsedByGodot
    fun captureNext(index: Int) {
        camera?.captureNext(index)
    }

    /** The newest picture for the screen and where it was taken, see ArCamera.show(). Empty if it was taken already. */
    @UsedByGodot
    fun takeFrame(): Dictionary = camera?.takeFrame() ?: Dictionary()

    @UsedByGodot
    fun stopCamera() {
        camera?.close()
        camera = null
    }

    override fun onMainPause() {
        camera?.paused = true
    }

    override fun onMainResume() {
        camera?.paused = false
    }

    override fun onMainDestroy() = stopCamera()
}
