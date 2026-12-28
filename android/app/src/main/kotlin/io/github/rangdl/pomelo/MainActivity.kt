package io.github.rangdl.pomelo

import android.content.Context
import android.net.wifi.WifiManager
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// 继承 AudioServiceActivity：audio_service 需要在 Activity 里挂载前台 Service
// 的绑定，才能把媒体控制下沉到后台 / 锁屏。
class MainActivity : AudioServiceActivity() {
    companion object {
        // 静态持有：Activity 被系统销毁重建（如配置变更/后台回收）时锁不丢，
        // 否则 Dart 侧引用计数还在，原生锁却没了，后续再也拿不到组播。
        private var multicastLock: WifiManager.MulticastLock? = null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // DLNA 发现需要在运行期持有 Wi-Fi 组播锁，否则 Android 会过滤组播包。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "pomelo/network",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "acquireMulticast" -> {
                    try {
                        if (multicastLock == null) {
                            val wifi = applicationContext.getSystemService(
                                Context.WIFI_SERVICE,
                            ) as? WifiManager
                            val lock = wifi?.createMulticastLock("pomelo-dlna")
                            lock?.setReferenceCounted(false)
                            lock?.acquire()
                            multicastLock = lock
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("acquire_failed", e.message, null)
                    }
                }
                "releaseMulticast" -> {
                    try {
                        multicastLock?.release()
                    } catch (_: Exception) {
                        // 忽略释放失败。
                    }
                    multicastLock = null
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }
}
