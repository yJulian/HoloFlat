package de.holoflat.shared

import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.media.Image
import java.io.File

/** A picture of a camera in the layout NV21, the only one that YuvImage takes. */
class Nv21(val data: ByteArray, val width: Int, val height: Int) {
    fun save(file: File) = file.outputStream().buffered().use {
        val yuv = YuvImage(data, ImageFormat.NV21, width, height, null)
        check(yuv.compressToJpeg(Rect(0, 0, width, height), 95, it)) { "cannot write ${file.name}" }
    }

    /** Turned clockwise by 0, 90, 180 or 270 degrees. */
    fun turned(degrees: Int): Nv21 {
        if (degrees == 0) return this
        val out = ByteArray(data.size)
        val (w, h) = width to height
        turn(w, h, degrees) { from, to -> out[to] = data[from] }
        // Two bytes of colour for each four pixels.
        val color = w * h
        turn(w / 2, h / 2, degrees) { from, to ->
            out[color + 2 * to] = data[color + 2 * from]
            out[color + 2 * to + 1] = data[color + 2 * from + 1]
        }
        return if (degrees == 180) Nv21(out, w, h) else Nv21(out, h, w)
    }

    private inline fun turn(w: Int, h: Int, degrees: Int, put: (Int, Int) -> Unit) {
        for (y in 0 until h) for (x in 0 until w) {
            put(y * w + x, when (degrees) {
                90 -> x * h + h - 1 - y
                180 -> (h - 1 - y) * w + w - 1 - x
                else -> (w - 1 - x) * h + y
            })
        }
    }

    companion object {
        fun of(image: Image): Nv21 {
            val (w, h) = image.width to image.height
            val out = ByteArray(w * h * 3 / 2)
            val y = image.planes[0]
            val (u, v) = image.planes[1] to image.planes[2]
            // Asked for only once: ARCore makes new ones each time, which start from the beginning.
            val (light, blue, red) = Triple(y.buffer, u.buffer, v.buffer)
            for (row in 0 until h) {
                light.position(row * y.rowStride)
                light.get(out, row * w, w)
            }
            var at = w * h
            for (row in 0 until h / 2) {
                for (col in 0 until w / 2) {
                    out[at++] = red.get(row * v.rowStride + col * v.pixelStride)
                    out[at++] = blue.get(row * u.rowStride + col * u.pixelStride)
                }
            }
            return Nv21(out, w, h)
        }
    }
}
