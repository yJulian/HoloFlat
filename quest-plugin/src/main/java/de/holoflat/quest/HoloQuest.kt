package de.holoflat.quest

import android.app.Activity
import android.app.PendingIntent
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
    private var stereo: StereoWindow? = null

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

    /** Starts both cameras, with smaller pictures if the wished size is not safe to use. Pictures are
     *  only stored after captureNext(). */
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

    /** Brings the room or the window to the front; each runs in a process of its own. This side stays open
     *  behind it, so coming back is quick. switch_mode() of the hybrid plugin ends this side first, which
     *  makes every switch a new start, and lets the person choose between two entries for the room. */
    @UsedByGodot
    fun show(room: Boolean): Boolean {
        val host = activity ?: return false
        val target = Intent(Intent.ACTION_MAIN)
            .setClassName(host, if (room) ROOM else WINDOW)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .putExtra("command_line_params", arrayOf(
                if (room) "--xr_mode_openxr" else "--xr_mode_regular", "--xr-mode", if (room) "on" else "off",
                "--explicit-hybrid-switch")) // or the hybrid plugin goes back to the window at once
        host.runOnUiThread { host.startActivity(if (room) target else throughHome(host, target)) }
        return true
    }

    /** Whether the 2D window can show each eye a picture of its own. */
    @UsedByGodot
    fun canShowStereo() = StereoWindow.possible

    @UsedByGodot
    fun showStereo(left: String, right: String, corners: FloatArray, area: IntArray, radius: Float) {
        val (host, page) = (activity ?: return) to (godot.renderView?.view ?: return)
        val s = stereo ?: StereoWindow(host, page).also { stereo = it }
        s.show(listOf(left, right), corners, area, radius)
    }

    @UsedByGodot
    fun hideStereo() {
        stereo?.hide()
    }

    /** From the room only the home environment can open a window beside other apps. */
    private fun throughHome(host: Activity, target: Intent): Intent {
        val later = PendingIntent.getActivity(host, 0, target,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        return Intent(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_HOME)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .putExtra("extra_launch_in_home_pending_intent", later)
    }

    companion object {
        const val TAG = "HoloQuest"
        private const val PICK = 7421
        private const val ROOM = "com.godot.game.GodotApp"
        private const val WINDOW = "org.godotengine.openxr.vendors.GodotPanelApp"
    }
}
