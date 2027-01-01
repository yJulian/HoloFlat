package de.holoflat.shared

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.util.Log
import java.io.File
import kotlin.concurrent.thread

/** The file picker of Android, which lists the internal storage and USB sticks. */
class FilePicker(private val picked: (String) -> Unit, private val failed: (String) -> Unit) {
    fun show(host: Activity) = host.runOnUiThread {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*")
        try {
            host.startActivityForResult(intent, PICK)
        } catch (e: Exception) {
            failed(e.toString())
        }
    }

    fun onResult(host: Activity, requestCode: Int, resultCode: Int, data: Intent?) {
        val uri = data?.data
        if (requestCode == PICK && resultCode == Activity.RESULT_OK && uri != null) {
            thread { copyIn(host, uri) }
        }
    }

    /** Works on a private copy, so pulling the stick out cannot break the running scan. */
    private fun copyIn(host: Activity, uri: Uri) {
        try {
            val target = File(host.cacheDir, "picked.holo")
            host.contentResolver.openInputStream(uri).use { input ->
                requireNotNull(input) { "no data" }
                target.outputStream().use { input.copyTo(it, 1 shl 20) }
            }
            picked(target.absolutePath)
        } catch (e: Exception) {
            Log.e("HoloFlat", "copy failed", e)
            failed(e.message ?: e.toString())
        }
    }

    private companion object {
        const val PICK = 7421
    }
}
