package com.ufomiao.love_time

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        PresenceEngine.activityCount++
        super.onCreate(savedInstanceState)
        // 界面重建或从最近任务恢复时会带着旧 Intent，不能当作又点了一次小组件。
        val fromHistory = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (savedInstanceState == null && !fromHistory) HomeWidgetChannel.onIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        HomeWidgetChannel.onIntent(intent)
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine =
        PresenceEngine.obtain(context)

    override fun onResume() {
        super.onResume()
        // 用户可能刚授予定位权限；只有应用可见时才能把服务升级为 location 类型。
        CompanionForegroundService.instance?.let {
            it.enterForeground()
            it.refresh()
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        PresenceEngine.activityCount--
        if (!isChangingConfigurations) PresenceEngine.releaseIfIdle()
    }
}

/**
 * 持有进程内唯一的 FlutterEngine。看台服务运行时，划掉界面不销毁引擎，
 * Dart 侧的同步与定位才能继续；界面与服务都结束后立即释放。
 */
internal object PresenceEngine {
    var activityCount = 0
    private var engine: FlutterEngine? = null

    fun obtain(context: Context): FlutterEngine = engine ?: run {
        val appContext = context.applicationContext
        FlutterEngine(appContext).also {
            engine = it
            PresenceChannel.attach(appContext, it.dartExecutor.binaryMessenger)
            HomeWidgetChannel.attach(appContext, it.dartExecutor.binaryMessenger)
        }
    }

    fun releaseIfIdle() {
        if (activityCount > 0 || CompanionForegroundService.instance != null) return
        PresenceChannel.detach()
        HomeWidgetChannel.detach()
        engine?.destroy()
        engine = null
    }
}

/**
 * 与 Dart 通信的通道。
 *
 * Dart → 原生：getDevicePresence、getForegroundApp、getLaunchableApps、getAppName(packageName)、
 * checkPermissions、openPermissionSettings(type)、
 * startCompanion(title, text)、stopCompanion、updateCompanion(title, text)、
 * setCompanionMode(mode, durationMs)、pauseCompanion(durationMs)、resumeCompanion、getCompanionState。
 *
 * 原生 → Dart：onDevicePresence(快照)、onCompanionState(看台状态)。
 */
internal object PresenceChannel {
    const val ON_PRESENCE = "onDevicePresence"
    const val ON_STATE = "onCompanionState"

    private const val NAME = "com.ufomiao.love_time/presence"

    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private var channel: MethodChannel? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        val collector = DevicePresenceCollector(context)
        channel = MethodChannel(messenger, NAME).apply {
            setMethodCallHandler { call, result -> handle(context, collector, call, result) }
        }
    }

    fun detach() {
        channel = null
    }

    /** 必须在主线程调用；Dart 尚未注册处理器时消息会被安全忽略。 */
    fun emit(method: String, arguments: Map<String, Any?>) {
        channel?.invokeMethod(method, arguments)
    }

    private fun handle(
        context: Context,
        collector: DevicePresenceCollector,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        when (call.method) {
            "getDevicePresence" -> inBackground(result) { collector.snapshot() }
            "getLaunchableApps" -> inBackground(result) { collector.launchableApps() }
            "getAppName" -> inBackground(result) { collector.appName(call.arguments as String) }
            "getForegroundApp" -> inBackground(result) {
                if (collector.screenState() == DevicePresenceCollector.SCREEN_ON) {
                    collector.foregroundApp()
                } else {
                    null
                }
            }
            "checkPermissions" -> result.success(collector.permissions())
            "openPermissionSettings" ->
                result.success(openSettings(context, call.argument<String>("type")))
            "startCompanion" -> result.success(
                CompanionForegroundService.start(
                    context, call.argument<String>("title"), call.argument<String>("text"),
                ),
            )
            "stopCompanion" -> {
                CompanionForegroundService.stop(context)
                result.success(null)
            }
            "updateCompanion" -> {
                val service = CompanionForegroundService.instance
                service?.updateSummary(call.argument("title"), call.argument("text"))
                result.success(service != null)
            }
            "setCompanionMode" -> {
                val mode = call.argument<String>("mode")
                val duration = call.duration(CompanionForegroundService.DEFAULT_ACTIVE_MS)
                if (mode !in CompanionForegroundService.REQUESTABLE_MODES || duration == null) {
                    result.error("bad_args", "mode 或 durationMs 无效", null)
                    return
                }
                val service = CompanionForegroundService.instance
                service?.setMode(mode!!, duration)
                result.success(service != null)
            }
            "pauseCompanion" -> {
                val duration = call.duration(CompanionForegroundService.DEFAULT_PAUSE_MS)
                if (duration == null) {
                    result.error("bad_args", "durationMs 无效", null)
                    return
                }
                CompanionForegroundService.setPausedUntil(
                    context, System.currentTimeMillis() + duration,
                )
                result.success(CompanionForegroundService.state(context))
            }
            "resumeCompanion" -> {
                CompanionForegroundService.setPausedUntil(context, 0L)
                result.success(CompanionForegroundService.state(context))
            }
            "getCompanionState" -> result.success(CompanionForegroundService.state(context))
            else -> result.notImplemented()
        }
    }

    /** 缺省时取 [default]；必须为正且不超过 24 小时，否则返回 null。 */
    private fun MethodCall.duration(default: Long): Long? {
        val value = (argument<Any>("durationMs") ?: return default) as? Number ?: return null
        return value.toLong().takeIf { it in 1..MAX_DURATION_MS }
    }

    private fun inBackground(result: MethodChannel.Result, block: () -> Any?) {
        executor.execute {
            val outcome = runCatching(block)
            main.post {
                outcome.fold(
                    onSuccess = result::success,
                    onFailure = { result.error("collect_failed", it.message, null) },
                )
            }
        }
    }

    private fun openSettings(context: Context, type: String?): Boolean {
        val appDetails = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", context.packageName, null),
        )
        val intent = when (type) {
            "usageAccess" -> Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
            "notifications" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            } else {
                appDetails
            }
            "locationService" -> Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)
            "batteryOptimization" -> Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            else -> appDetails
        }
        // 部分国产 ROM 缺少专用设置页，退回应用详情页。
        for (candidate in listOf(intent, appDetails)) {
            try {
                context.startActivity(candidate.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return true
            } catch (_: ActivityNotFoundException) {
                continue
            }
        }
        return false
    }

    private const val MAX_DURATION_MS = 24 * 60 * 60_000L
}
