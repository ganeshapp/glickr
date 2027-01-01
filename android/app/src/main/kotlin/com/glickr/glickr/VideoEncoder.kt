package com.glickr.glickr

import android.content.Context
import androidx.media3.common.util.UnstableApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** Scope native callbacks to their export, including across a timeout/retry. */
@UnstableApi
internal class VideoEncoder(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "com.glickr.glickr/video")
    private var current: Active? = null

    private class Active(
        val id: String,
        val job: VideoTranscode,
        val reply: MethodChannel.Result,
    )

    init {
        channel.setMethodCallHandler { call, reply ->
            when (call.method) {
                "encode" -> encode(call, reply)
                "cancel" -> {
                    if (current?.id == call.argument<String>("id")) cancel()
                    reply.success(null)
                }
                else -> reply.notImplemented()
            }
        }
    }

    private fun encode(call: MethodCall, reply: MethodChannel.Result) {
        try {
            val id = requireNotNull(call.argument<String>("id"))
            val source = File(requireNotNull(call.argument<String>("source")))
            val output = File(requireNotNull(call.argument<String>("output")))
            require(source.isFile && !output.exists() && output != source)
            cancel()
            val job = VideoTranscode(
                context, source, output,
                requireNotNull(call.argument<Int>("width")),
                requireNotNull(call.argument<Int>("height")),
                requireNotNull(call.argument<Int>("bitrate")),
                call.argument<Boolean>("software") == true,
                progress = { percent ->
                    if (current?.id == id) {
                        channel.invokeMethod("progress", mapOf("id" to id, "percent" to percent))
                    }
                },
                complete = { error ->
                    if (current?.id == id) {
                        current = null
                        if (error == null) reply.success(null)
                        else reply.error(error, "Could not prepare the video", null)
                    }
                }
            )
            current = Active(id, job, reply)
            job.start()
        } catch (_: Exception) {
            if (current?.reply === reply) current = null
            reply.error("encode", "Could not start the video encoder", null)
        }
    }

    private fun cancel() {
        val active = current ?: return
        current = null
        active.job.cancel()
        active.reply.error("cancelled", "Cancelled", null)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        cancel()
    }
}
