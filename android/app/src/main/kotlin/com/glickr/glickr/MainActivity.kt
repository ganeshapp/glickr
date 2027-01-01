package com.glickr.glickr

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    // Serialise imports, recovery and cleanup even across Activity recreation.
    // A scan cannot see half an import while a cloud provider is still streaming.
    private companion object {
        val io = Executors.newSingleThreadExecutor()
    }

    private var channel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "com.glickr.glickr/incoming_share"
        ).also { channel ->
            val context = applicationContext
            channel.setMethodCallHandler { call, result ->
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
        receive(intent)
    }

    private fun receive(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return
        val context = applicationContext
        io.execute {
            ShareInbox.receive(context, intent)
            runOnUiThread { channel?.invokeMethod("changed", null) }
        }
    }
}
