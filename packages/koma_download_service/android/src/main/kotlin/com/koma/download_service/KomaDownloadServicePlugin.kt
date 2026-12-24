package com.koma.download_service

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Registers the download foreground service channel on every FlutterEngine.
 * This includes the MainActivity engine and the WorkManager background engine,
 * so the recovery runner can start and update its own notification.
 */
class KomaDownloadServicePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var appContext: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(
            binding.binaryMessenger,
            "com.koma.koma/download_service",
        ).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = appContext
        if (context == null) {
            result.success(null)
            return
        }
        when (call.method) {
            "startDownloadService" -> {
                val title = call.argument<String>("title") ?: "Downloading chapters"
                val body = call.argument<String>("body") ?: "Preparing queue"
                val done = (call.argument<Any?>("done") as? Number)?.toInt() ?: 0
                val total = (call.argument<Any?>("total") as? Number)?.toInt() ?: 0
                DownloadForegroundService.start(context, title, body, done, total)
                result.success(null)
            }
            "updateDownloadService" -> {
                val title = call.argument<String>("title") ?: "Downloading chapters"
                val body = call.argument<String>("body") ?: "Preparing queue"
                val done = (call.argument<Any?>("done") as? Number)?.toInt() ?: 0
                val total = (call.argument<Any?>("total") as? Number)?.toInt() ?: 0
                DownloadForegroundService.update(context, title, body, done, total)
                result.success(null)
            }
            "stopDownloadService" -> {
                DownloadForegroundService.stop(context)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }
}
