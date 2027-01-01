package com.glickr.glickr

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import java.io.File
import java.security.DigestOutputStream
import java.security.MessageDigest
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
    fun streams(intent: Intent): List<Uri> {
        val streams = linkedSetOf<Uri>()
        // Some senders supply a single URI with SEND_MULTIPLE, or put the
        // grant only in ClipData. Do not lose that fallback to a bad extra.
        try {
            when (val extra = intent.extras?.get(Intent.EXTRA_STREAM)) {
                is Uri -> streams.add(extra)
                is List<*> -> streams.addAll(extra.filterIsInstance<Uri>())
            }
        } catch (_: RuntimeException) {
            // Continue with ClipData and the data URI.
        }
        // Usually ClipData is a second copy of EXTRA_STREAM carrying URI
        // grants. Some providers supply only ClipData or a single data URI.
        intent.clipData?.let { clip ->
            for (i in 0 until clip.itemCount) clip.getItemAt(i).uri?.let { streams.add(it) }
        }
        if (streams.isEmpty()) intent.data?.let { streams.add(it) }
        return streams.toList()
    }

    fun receive(context: Context, uris: List<Uri>, arrival: Long, completed: () -> Unit) {
        // Use the arrival time, even if an earlier cloud download occupied
        // the worker. Dart uses it to recognize retries while picking.
        val id = "$arrival-${UUID.randomUUID()}-${uris.size.coerceAtLeast(1)}"
        val dir = File(root(context), id)
        if (!runCatching { dir.mkdirs() }.getOrDefault(false)) {
            unsaved.add(id)
            return
        }
        for ((index, uri) in uris.withIndex()) {
            // Never resolve a provider's URI into a path or use a supplied
            // filename. Google Photos can return an anonymous network pipe.
            val temp = File(dir, ".part")
            try {
                if (uri.scheme != ContentResolver.SCHEME_CONTENT) continue
                val input = context.contentResolver.openInputStream(uri) ?: continue
                val digest = MessageDigest.getInstance("SHA-256")
                input.use { source ->
                    DigestOutputStream(temp.outputStream(), digest).use { output ->
                        source.copyTo(output, 64 * 1024)
                    }
                }
                val ext = mediaExtension(temp) ?: continue
                val name = index.toString().padStart(8, '0')
                val hash = digest.digest().joinToString("") { "%02x".format(it) }
                check(temp.renameTo(File(dir, "$name-$hash.$ext")))
            } catch (_: Exception) {
                // Missing grant, broken stream or insufficient room. Keep
                // importing the rest. pending() counts every missing file.
            } finally {
                temp.delete()
                completed()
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
