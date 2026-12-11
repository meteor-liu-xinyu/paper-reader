package com.example.paper_reader

import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 只暴露设备名。引入插件只为这一个字符串不划算，五行原生代码就够。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "paper_reader/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "name" -> result.success(deviceName())
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * `Build.MODEL` 是「Pixel 7」「SM-G991B」这类用户能对上的名字。
     * 厂商名只在型号里没带厂牌时补上，避免「samsung SM-G991B」这种长串。
     */
    private fun deviceName(): String {
        val manufacturer = Build.MANUFACTURER.orEmpty().trim()
        val model = Build.MODEL.orEmpty().trim()
        if (model.isEmpty()) return "Android 设备"
        val branded = manufacturer.isNotEmpty() &&
            model.lowercase().startsWith(manufacturer.lowercase())
        if (branded) return model
        return listOf(manufacturer, model).filter { it.isNotEmpty() }.joinToString(" ")
    }
}
