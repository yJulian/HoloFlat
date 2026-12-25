package de.holoflat.quest

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.util.Log
import org.godotengine.godot.Godot
import org.godotengine.godot.plugin.GodotPlugin
import org.godotengine.godot.plugin.SignalInfo
import org.godotengine.godot.plugin.UsedByGodot
import java.io.File
import kotlin.concurrent.thread

/** What Godot cannot do on its own: the headset cameras and files on a USB stick. */
class HoloQuest(godot: Godot) : GodotPlugin(godot) {
    private var cameras: HeadsetCameras? = null

    override fun getPluginName() = "HoloQuest"

    override fun getPluginSignals() = setOf(
        SignalInfo("file_picked", String::class.java),
        SignalInfo("file_failed", String::class.java),
        SignalInfo("image_saved", String::class.java),
        SignalInfo("camera_failed", String::class.java),
    )

    /** Shows the system file picker, which lists internal storage and USB sticks. */
    @UsedByGodot
    fun pickFile() {
        val host = activity ?: return
        host.runOnUiThread {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*")
            try {
                host.startActivityForResult(intent, PICK)
            } catch (e: Exception) {
                emitSignal("file_failed", e.toString())
            }
        }
    }

    override fun onMainActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val uri = data?.data
        if (requestCode == PICK && resultCode == Activity.RESULT_OK && uri != null) {
            thread { copyIn(uri) }
        }
    }

    /** Works on a private copy, so pulling the stick out cannot break the running scan. */
    private fun copyIn(uri: Uri) {
        try {
            val host = activity ?: return
            val target = File(host.cacheDir, "picked.holo")
            host.contentResolver.openInputStream(uri).use { input ->
                requireNotNull(input) { "no data" }
                target.outputStream().use { input.copyTo(it, 1 shl 20) }
            }
            emitSignal("file_picked", target.absolutePath)
        } catch (e: Exception) {
            Log.e(TAG, "copy failed", e)
            emitSignal("file_failed", e.message ?: e.toString())
        }
    }

    /** Starts both cameras. Pictures are only stored after captureNext(). */
    @UsedByGodot
    fun startCameras(folder: String, width: Int, height: Int) {
        val host = activity ?: return
        cameras?.close()
        cameras = HeadsetCameras(host, File(folder), width, height,
            { emitSignal("image_saved", it) }, { emitSignal("camera_failed", it) }).also { it.open() }
    }

    @UsedByGodot
    fun captureNext(index: Int) {
        cameras?.captureNext(index)
    }

    @UsedByGodot
    fun stopCameras() {
        cameras?.close()
        cameras = null
    }

    override fun onMainPause() = stopCameras()

    companion object {
        const val TAG = "HoloQuest"
        private const val PICK = 7421
    }
}
