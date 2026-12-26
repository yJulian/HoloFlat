package de.holoflat.quest

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapShader
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.PorterDuff
import android.graphics.Shader
import android.util.Log
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import java.lang.reflect.Method
import kotlin.concurrent.thread

/** A photo in 3D inside the 2D window: a surface over the page of Godot, whose left half goes to the left eye
 *  and whose right half to the right one. */
class StereoWindow(private val host: Activity, private val page: View) {
    private var view: SurfaceView? = null
    private var wish = 0 // tells pictures that come too late from the one that is wanted now

    /** `corners` are the places in the left and then the right photo, from 0 to 1, that belong into the
     *  corners of `area` (left, top, width, height in pixels of the page), clockwise from the top left. */
    fun show(files: List<String>, corners: FloatArray, area: IntArray, radius: Float) = host.runOnUiThread {
        hide()
        val mine = wish
        thread {
            try {
                val both = draw(files, corners, area[2], area[3], radius)
                host.runOnUiThread { if (mine == wish) add(both, area) }
            } catch (e: Exception) {
                Log.e(HoloQuest.TAG, "no 3D photo", e)
            }
        }
    }

    fun hide() = host.runOnUiThread {
        wish++
        view?.let { (it.parent as? ViewGroup)?.removeView(it) }
        view = null
    }

    private fun draw(files: List<String>, corners: FloatArray, w: Int, h: Int, radius: Float): Bitmap {
        val both = Bitmap.createBitmap(2 * w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(both)
        for ((eye, file) in files.withIndex()) {
            val size = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file, size)
            // Shrinking by more than half in one go would make edges flicker.
            val smaller = BitmapFactory.Options().apply { inSampleSize = Integer.highestOneBit(maxOf(1, size.outWidth / (w * 5 / 4))) }
            val photo = requireNotNull(BitmapFactory.decodeFile(file, smaller)) { "cannot read $file" }
            val from = FloatArray(8) { corners[eye * 8 + it] * if (it % 2 == 0) photo.width else photo.height }
            val (l, r, b) = Triple((eye * w).toFloat(), ((eye + 1) * w).toFloat(), h.toFloat())
            val turn = Matrix()
            check(turn.setPolyToPoly(from, 0, floatArrayOf(l, 0f, r, 0f, r, b, l, b), 0, 4)) { "impossible corners" }
            val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
            paint.shader = BitmapShader(photo, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP).apply { setLocalMatrix(turn) }
            canvas.drawRoundRect(l, 0f, r, b, radius, radius, paint)
        }
        return both
    }

    private fun add(both: Bitmap, area: IntArray) {
        val new = SurfaceView(host)
        new.setZOrderOnTop(true) // Godot draws into a surface as well
        new.holder.setFormat(PixelFormat.TRANSLUCENT)
        new.holder.setFixedSize(both.width, both.height)
        new.holder.addCallback(object : SurfaceHolder.Callback {
            private var split = false

            override fun surfaceCreated(holder: SurfaceHolder) {
                split = false // each new surface starts with the same picture for both eyes
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                // Not right here: this runs inside of a change that the call below makes again.
                new.post {
                    if (new !== view || !holder.surface.isValid) return@post
                    try {
                        if (!split) compose?.invoke(null, new, SIDE_BY_SIDE)
                        split = true
                        val canvas = holder.lockCanvas() ?: return@post
                        canvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
                        canvas.drawBitmap(both, null, canvas.clipBounds, null)
                        holder.unlockCanvasAndPost(canvas)
                        Log.i(HoloQuest.TAG, "3D photo ${width}x$height at ${area.toList()}")
                    } catch (e: Exception) {
                        Log.e(HoloQuest.TAG, "no 3D photo", e)
                        hide()
                    }
                }
            }

            override fun surfaceDestroyed(holder: SurfaceHolder) {}
        })
        val content = host.findViewById<FrameLayout>(android.R.id.content)
        val (at, zero) = IntArray(2) to IntArray(2)
        page.getLocationInWindow(at)
        content.getLocationInWindow(zero)
        view = new
        content.addView(new, FrameLayout.LayoutParams(area[2], area[3]).apply {
            leftMargin = at[0] - zero[0] + area[0]
            topMargin = at[1] - zero[1] + area[1]
        })
    }

    companion object {
        private const val SIDE_BY_SIDE = 1 // SurfaceControlExt.STEREO_COMPOSITION_SIDE_BY_SIDE

        /** Part of Horizon OS since SDK 207. By name, so that building needs no library of Meta. */
        @SuppressLint("PrivateApi")
        private val compose: Method? = try {
            Class.forName("metavr.view.SurfaceViewExt")
                .getMethod("setStereoComposition", SurfaceView::class.java, Int::class.javaPrimitiveType)
        } catch (e: ReflectiveOperationException) {
            Log.i(HoloQuest.TAG, "no 3D in windows: $e")
            null
        }

        val possible get() = compose != null
    }
}
