package com.glickr.glickr

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import java.io.File
import java.util.UUID

/**
 * Called only on MainActivity's serial worker. A batch directory records the
 * number sent. Only complete files get an extension, so even a process death
 * during a multi-file import leaves earlier files recoverable in send order.
 */
internal object ShareInbox {
    private val batchName = Regex("""\d+-[0-9a-f-]{36}-\d+""")
    // Even if storage is completely full, let Dart report a failed import.
    private val unsaved = mutableSetOf<String>()

    private fun root(context: Context) = File(context.noBackupFilesDir, "incoming-share")

    @Suppress("DEPRECATION") // The typed parcelable getters require API 33.
    private fun streams(intent: Intent): List<Uri> {
        val streams = linkedSetOf<Uri>()
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let { streams.addAll(it) }
        } else {
            intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { streams.add(it) }
        }
        // Usually ClipData is a second copy of EXTRA_STREAM carrying URI
        // grants. Some providers supply only ClipData or a single data URI.
        intent.clipData?.let { clip ->
            for (i in 0 until clip.itemCount) clip.getItemAt(i).uri?.let { streams.add(it) }
        }
        if (streams.isEmpty()) intent.data?.let { streams.add(it) }
        return streams.toList()
    }

    fun receive(context: Context, intent: Intent) {
        val uris = try {
            streams(intent)
        } catch (_: RuntimeException) {
            emptyList()
        }
        val id = "${System.currentTimeMillis()}-${UUID.randomUUID()}-${uris.size.coerceAtLeast(1)}"
        val dir = File(root(context), id)
        if (!dir.mkdirs()) {
            unsaved.add(id)
            return
        }
        for ((index, uri) in uris.withIndex()) {
            // Never resolve a provider's URI into a path or use a supplied
            // filename. Google Photos can return an anonymous network pipe.
            if (uri.scheme != ContentResolver.SCHEME_CONTENT) continue
            val temp = File(dir, ".part")
            try {
                val input = context.contentResolver.openInputStream(uri) ?: continue
                input.use { source ->
                    temp.outputStream().use { output -> source.copyTo(output, 64 * 1024) }
                }
                val ext = mediaExtension(temp) ?: continue
                val name = index.toString().padStart(8, '0')
                check(temp.renameTo(File(dir, "$name.$ext")))
            } catch (_: Exception) {
                // Missing grant, broken stream or insufficient room. Keep
                // importing the rest. pending() counts every missing file.
            } finally {
                temp.delete()
            }
        }
    }

    // Check the actual container, not a sender's selection-wide MIME type.
    // No bitmap pixels are decoded and no file is recompressed here.
    private fun mediaExtension(file: File): String? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, bounds)
        if (bounds.outWidth > 0 && bounds.outHeight > 0) {
            return when (bounds.outMimeType) {
                "image/jpeg" -> "jpg"
                "image/png" -> "png"
                "image/webp" -> "webp"
                "image/heif" -> "heif"
                "image/heic" -> "heic"
                "image/avif" -> "avif"
                else -> null
            }
        }
        val metadata = MediaMetadataRetriever()
        try {
            metadata.setDataSource(file.path)
            if (metadata.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) != "yes") {
                return null
            }
            return when (metadata.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE)) {
                "video/mp4" -> "mp4"
                "video/quicktime" -> "mov"
                "video/x-m4v" -> "m4v"
                "video/webm" -> "webm"
                "video/x-matroska" -> "mkv"
                "video/3gpp" -> "3gp"
                "video/3gpp2" -> "3g2"
                else -> null
            }
        } finally {
            metadata.release()
        }
    }

    fun pending(context: Context): List<Map<String, Any>> {
        val root = root(context)
        val saved = root.list().orEmpty().filter { batchName.matches(it) }
        return (saved + unsaved).sorted().map { id ->
            val dir = File(root, id)
            File(dir, ".part").delete()
            val paths = dir.listFiles().orEmpty().filter { it.isFile && !it.isHidden }
                .sortedBy { it.name }.map { it.absolutePath }
            val expected = id.substringAfterLast('-').toInt()
            mapOf("id" to id, "paths" to paths, "failed" to expected - paths.size)
        }
    }

    fun acknowledge(context: Context, id: String) {
        require(batchName.matches(id))
        val dir = File(root(context), id)
        check(!dir.exists() || dir.deleteRecursively())
        unsaved.remove(id)
    }
}
