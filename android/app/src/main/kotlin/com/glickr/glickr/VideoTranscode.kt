package com.glickr.glickr

import android.content.Context
import android.media.MediaCodecList
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.Presentation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.google.common.collect.ImmutableList
import java.io.File
import kotlin.math.roundToInt

/**
 * One export, one looper. Media3 can wait for a codec during cancellation.
 * Keep that wait off the Flutter thread and out of the next attempt's looper.
 * Only the caller can promote a completed, scrubbed output into the queue.
 */
@UnstableApi
internal class VideoTranscode(
    private val context: Context,
    private val source: File,
    private val output: File,
    private val longEdge: Int,
    private val shortEdge: Int,
    private val bitrate: Int,
    private val software: Boolean,
    private val progress: (Int) -> Unit,
    private val complete: (String?) -> Unit,
) {
    private val thread = HandlerThread("glickr-export")
    private val main = Handler(Looper.getMainLooper())
    private lateinit var worker: Handler
    private var transformer: Transformer? = null
    private var finished = false
    @Volatile private var cancelled = false

    fun start() {
        thread.start()
        worker = Handler(thread.looper)
        worker.post {
            try {
                export()
            } catch (_: Exception) {
                finish("encode")
            }
        }
    }

    fun cancel() {
        cancelled = true
        worker.post { finish("cancelled") }
    }

    private data class Tracks(val width: Int, val height: Int, val hasAudio: Boolean)

    // Read the actual tracks, including camera rotation. A shared file often
    // has no usable dimensions in the gallery picker’s AssetEntity.
    private fun inspect(file: File, checkOutput: Boolean = false): Tracks {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.path)
            var video: MediaFormat? = null
            var audio = false
            for (index in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(index)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/") && video == null) {
                    if (checkOutput) check(mime == MimeTypes.VIDEO_H264)
                    video = format
                } else if (mime.startsWith("audio/")) {
                    if (checkOutput) check(mime == MimeTypes.AUDIO_AAC)
                    audio = true
                }
            }
            val format = checkNotNull(video)
            val width = format.getInteger(MediaFormat.KEY_WIDTH)
            val height = format.getInteger(MediaFormat.KEY_HEIGHT)
            check(width > 0 && height > 0)
            val rotation = if (format.containsKey(MediaFormat.KEY_ROTATION)) {
                format.getInteger(MediaFormat.KEY_ROTATION)
            } else 0
            return if (rotation % 180 != 0) Tracks(height, width, audio)
            else Tracks(width, height, audio)
        } finally {
            extractor.release()
        }
    }

    private fun export() {
        if (cancelled) return finish("cancelled")
        val input = inspect(source)
        val scale = minOf(
            1.0,
            longEdge.toDouble() / maxOf(input.width, input.height),
            shortEdge.toDouble() / minOf(input.width, input.height),
        )
        // Even dimensions, preserve aspect ratio, never crop a portrait clip.
        fun fit(edge: Int) = ((edge * scale / 2).roundToInt() * 2).coerceAtLeast(2)
        val presentation = Presentation.createForWidthAndHeight(
            fit(input.width), fit(input.height), Presentation.LAYOUT_SCALE_TO_FIT
        )
        val item = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(source)))
            .setEffects(Effects(emptyList(), listOf(presentation)))
            .build()
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(item).build())
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()

        val encoders = DefaultEncoderFactory.Builder(context)
            .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(bitrate).build())
            .setEnableFallback(true)
        if (software) {
            // Retry once without the vendor hardware encoder. Do not copy
            // the source through unchanged: it may contain location data.
            val codecs = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
                it.isEncoder && if (Build.VERSION.SDK_INT >= 29) it.isSoftwareOnly
                else it.name.startsWith("OMX.google.", true) || it.name.startsWith("c2.android.", true)
            }
            encoders.setVideoEncoderSelector { mime ->
                ImmutableList.copyOf(codecs.filter { it.supportedTypes.contains(mime) })
            }
        }

        val encoder = Transformer.Builder(context)
            .setLooper(thread.looper)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(encoders.build())
            .setMaxDelayBetweenMuxerSamplesMs(30_000L)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    if (finished || cancelled) return
                    try {
                        val result = inspect(output, checkOutput = true)
                        check(!input.hasAudio || result.hasAudio)
                        finish(null)
                    } catch (_: Exception) {
                        finish("invalid_output")
                    }
                }

                override fun onError(
                    composition: Composition,
                    exportResult: ExportResult,
                    exportException: ExportException,
                ) {
                    finish("encode")
                }
            })
            .build()
        transformer = encoder
        if (cancelled) return finish("cancelled")
        encoder.start(composition, output.path)
        poll()
    }

    private fun poll() {
        if (finished || cancelled) return
        val holder = ProgressHolder()
        try {
            if (transformer?.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                main.post { if (!cancelled) progress(holder.progress) }
            }
            worker.postDelayed({ poll() }, 300)
        } catch (_: Exception) {
            finish("encode")
        }
    }

    private fun finish(error: String?) {
        if (finished) return
        finished = true
        worker.removeCallbacksAndMessages(null)
        if (error != null) {
            runCatching { transformer?.cancel() }
            output.delete()
        }
        transformer = null
        thread.quitSafely()
        main.post {
            if (cancelled) output.delete() else complete(error)
        }
    }
}
