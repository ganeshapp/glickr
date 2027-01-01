package com.glickr.glickr

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

@OptIn(UnstableApi::class)
class MainActivity : FlutterActivity() {
    // Serialise imports, recovery and cleanup even across Activity recreation.
    // A scan cannot see half an import while a cloud provider is still streaming.
    private companion object {
        val io = Executors.newSingleThreadExecutor()
        val main = Handler(Looper.getMainLooper())
        // Main thread only. An in-flight Google Photos download may outlive
        // an Activity. Notify the currently attached engine, not the old one.
        var listener: MethodChannel? = null
        var reading = 0
        var total = 0
        var done = 0

        fun reportProgress() {
            if (reading > 0) {
                listener?.invokeMethod("progress", mapOf("done" to done, "total" to total))
            }
        }
    }

    private var channel: MethodChannel? = null
    private var video: VideoEncoder? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        video = VideoEncoder(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "com.glickr.glickr/incoming_share"
        ).also { channel ->
            val context = applicationContext
            channel.setMethodCallHandler { call, result ->
                if (call.method == "pending") {
                    listener = channel
                    // Respond before the pending scan waits behind the import.
                    reportProgress()
                }
                io.execute {
                    try {
                        when (call.method) {
                            "pending" -> result.success(ShareInbox.pending(context))
                            "acknowledge" -> {
                                ShareInbox.acknowledge(context, call.arguments as String)
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    } catch (_: Exception) {
                        result.error("share_storage", "Couldn't access shared files", null)
                    }
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        video?.dispose()
        video = null
        if (listener === channel) listener = null
        channel?.setMethodCallHandler(null)
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A restored activity gets its original intent again. Dart asks for the
        // unclaimed copies on disk, never a second read from the sender.
        if (savedInstanceState == null &&
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0
        ) receive(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        receive(intent)
    }

    private fun receive(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return
        val context = applicationContext
        val arrival = System.currentTimeMillis()
        val uris = ShareInbox.streams(intent)
        if (listener == null) {
            // A cold start may still be checking the saved GitHub session.
            Toast.makeText(context, "Opening shared media…", Toast.LENGTH_SHORT).show()
        }
        reading++
        total += uris.size
        reportProgress()
        io.execute {
            try {
                ShareInbox.receive(context, uris, arrival) {
                    main.post {
                        done++
                        reportProgress()
                    }
                }
            } finally {
                main.post {
                    if (--reading == 0) {
                        total = 0
                        done = 0
                        listener?.invokeMethod("changed", null)
                    }
                }
            }
        }
    }
}
