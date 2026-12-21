package com.samlytics.attenlume

import android.app.ActivityManager
import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Method channel reporting total device memory in bytes to Dart for AI model
 * recommendation and context sizing [P3-11, P3-13, FR-AI-01].
 */
object DeviceMemoryChannel : MethodChannel.MethodCallHandler {
    private const val CHANNEL = "com.samlytics.attenlume/device_memory"
    private const val METHOD_TOTAL_BYTES = "totalBytes"
    private var channel: MethodChannel? = null
    private var appContext: Context? = null

    fun attach(messenger: BinaryMessenger, context: Context) {
        channel?.setMethodCallHandler(null)
        appContext = context.applicationContext
        val ch = MethodChannel(messenger, CHANNEL)
        ch.setMethodCallHandler(this)
        channel = ch
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != METHOD_TOTAL_BYTES) {
            result.notImplemented()
            return
        }
        val totalBytes: Long? = try {
            val manager =
                appContext?.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            if (manager == null) {
                null
            } else {
                val info = ActivityManager.MemoryInfo()
                manager.getMemoryInfo(info)
                val total = info.totalMem
                if (total > 0L) total else null
            }
        } catch (_: Exception) {
            null
        }
        result.success(totalBytes)
    }
}
