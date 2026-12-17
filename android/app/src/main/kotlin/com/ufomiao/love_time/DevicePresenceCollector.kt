package com.ufomiao.love_time

import android.Manifest
import android.app.AppOpsManager
import android.app.KeyguardManager
import android.app.NotificationManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.location.LocationManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.view.inputmethod.InputMethodManager
import java.text.Collator

/** 前台应用会话：[sinceMs] 为本次连续使用的起点。 */
data class ForegroundSession(val packageName: String, val sinceMs: Long)

/**
 * 按时间顺序消费 UsageEvents，推导当前前台应用。
 *
 * - 桌面：视为「没有在用应用」，结束当前会话；
 * - 输入法 / 系统 UI / 权限弹窗：只是浮层，忽略，不打断当前会话；
 * - 同一应用离开后 [RESUME_GRACE_MS] 内回来，停留时长连续计算。
 */
class ForegroundSessionTracker(
    private val launchers: Set<String>,
    private val overlays: Set<String>,
) {
    var current: ForegroundSession? = null
        private set

    /** 是否见过足以确定前台状态的事件；为 false 时应扩大查询窗口。 */
    var conclusive = false
        private set

    private var paused = false
    private var last: ForegroundSession? = null
    private var lastEndMs = 0L

    fun onEvent(type: Int, packageName: String?, timeMs: Long) {
        when (type) {
            RESUMED -> {
                if (packageName == null || packageName in overlays) return
                conclusive = true
                if (packageName in launchers) {
                    endSession(timeMs)
                    return
                }
                paused = false
                if (current?.packageName == packageName) return
                endSession(timeMs)
                val previous = last
                current = if (previous?.packageName == packageName &&
                    timeMs - lastEndMs <= RESUME_GRACE_MS
                ) {
                    previous
                } else {
                    ForegroundSession(packageName, timeMs)
                }
            }
            PAUSED -> if (current?.packageName == packageName) paused = true
            // 应用内跳转时旧页面的 STOPPED 晚于新页面的 RESUMED，此时 paused 已复位，不会误判。
            STOPPED -> if (paused && current?.packageName == packageName) endSession(timeMs)
            SCREEN_NON_INTERACTIVE, DEVICE_SHUTDOWN, DEVICE_STARTUP -> {
                conclusive = true
                endSession(timeMs)
            }
        }
    }

    private fun endSession(timeMs: Long) {
        // 没有进行中的会话时保留 last，途经桌面再返回仍可续上。
        current?.let {
            last = it
            lastEndMs = timeMs
        }
        current = null
        paused = false
    }

    companion object {
        const val RESUME_GRACE_MS = 30_000L

        // UsageEvents.Event 常量；部分在低版本 SDK 中不存在，故直接使用其稳定数值。
        const val RESUMED = 1
        const val PAUSED = 2
        const val SCREEN_NON_INTERACTIVE = 16
        const val STOPPED = 23
        const val DEVICE_SHUTDOWN = 26
        const val DEVICE_STARTUP = 27
    }
}

/** 采集设备微状态。[snapshot] 与 [foregroundApp] 涉及跨进程查询，应在后台线程调用。 */
class DevicePresenceCollector(context: Context) {
    private val context = context.applicationContext

    /** 完整快照，键名即 MethodChannel 协议。息屏 / 锁屏时不再上报前台应用。 */
    fun snapshot(): Map<String, Any?> {
        val screen = screenState()
        return mapOf(
            "screenState" to screen,
            "foregroundApp" to if (screen == SCREEN_ON) foregroundApp() else null,
            "battery" to battery(),
            "audio" to audio(),
            "usagePermission" to hasUsagePermission(),
            "timestamp" to System.currentTimeMillis(),
        )
    }

    fun isInteractive(): Boolean =
        (context.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive

    /** 息屏优先于锁屏，锁屏优先于亮屏使用中。 */
    fun screenState(): String {
        val keyguard = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        return when {
            !isInteractive() -> SCREEN_OFF
            keyguard.isKeyguardLocked -> SCREEN_LOCKED
            else -> SCREEN_ON
        }
    }

    /** 当前前台应用；未授权、停留在桌面或无法判断时返回 null。 */
    fun foregroundApp(): Map<String, Any?>? {
        if (!hasUsagePermission()) return null
        val now = System.currentTimeMillis()
        val launchers = launcherPackages()
        val overlays = overlayPackages() - launchers
        for (window in LOOKBACK_WINDOWS_MS) {
            val tracker = ForegroundSessionTracker(launchers, overlays)
            if (!replayEvents(tracker, now - window, now)) return null
            if (!tracker.conclusive) continue
            val session = tracker.current ?: return null
            return mapOf(
                "packageName" to session.packageName,
                "appName" to appName(session.packageName),
                "since" to session.sinceMs,
                "durationMs" to (now - session.sinceMs).coerceAtLeast(0L),
            )
        }
        return null
    }

    private fun replayEvents(tracker: ForegroundSessionTracker, from: Long, to: Long): Boolean {
        val manager = context.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
        return try {
            // 用户未解锁时系统返回 null。
            val events: UsageEvents = manager.queryEvents(from, to) ?: return false
            val event = UsageEvents.Event()
            while (events.getNextEvent(event)) {
                tracker.onEvent(event.eventType, event.packageName, event.timeStamp)
            }
            true
        } catch (_: SecurityException) {
            false
        }
    }

    private fun mainActivities(category: String): List<ResolveInfo> {
        val intent = Intent(Intent.ACTION_MAIN).addCategory(category)
        val pm = context.packageManager
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.queryIntentActivities(intent, PackageManager.ResolveInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.queryIntentActivities(intent, 0)
        }
    }

    /** 仅供本机敏感应用选择器使用。一个应用可能有多个桌面入口。 */
    fun launchableApps(): Map<String, String> {
        val pm = context.packageManager
        val collator = Collator.getInstance()
        return mainActivities(Intent.CATEGORY_LAUNCHER)
            .distinctBy { it.activityInfo.packageName }
            .map { it.activityInfo.packageName to it.activityInfo.applicationInfo.loadLabel(pm).toString() }
            .sortedWith(compareBy(collator) { it.second })
            .toMap()
    }

    private fun launcherPackages(): Set<String> {
        val resolved = mainActivities(Intent.CATEGORY_HOME)
        // 系统设置带有负优先级的 FallbackHome，它不是桌面，不能把「设置」也过滤掉。
        return resolved.filter { it.priority >= 0 }.map { it.activityInfo.packageName }.toSet()
    }

    private fun overlayPackages(): Set<String> {
        val ime = context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
        return SYSTEM_OVERLAYS + ime.enabledInputMethodList.map { it.packageName }
    }

    fun appName(packageName: String): String {
        val pm = context.packageManager
        return try {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getApplicationInfo(packageName, PackageManager.ApplicationInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getApplicationInfo(packageName, 0)
            }
            pm.getApplicationLabel(info).toString()
        } catch (_: PackageManager.NameNotFoundException) {
            packageName
        }
    }

    private fun battery(): Map<String, Any?> {
        val intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val manager = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        val raw = intent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = intent?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val level = if (raw >= 0 && scale > 0) {
            raw * 100 / scale
        } else {
            manager.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        }
        val status = intent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val plugged = intent?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        return mapOf(
            "level" to level.takeIf { it in 0..100 },
            "charging" to (status == BatteryManager.BATTERY_STATUS_CHARGING ||
                (status == BatteryManager.BATTERY_STATUS_FULL && plugged != 0)),
        )
    }

    private fun audio(): Map<String, Any?> {
        val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val outputs = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type }
        return mapOf(
            "ringerMode" to when (manager.ringerMode) {
                AudioManager.RINGER_MODE_SILENT -> "silent"
                AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
                else -> "normal"
            },
            "mediaMuted" to (manager.getStreamVolume(AudioManager.STREAM_MUSIC) == 0),
            "headphones" to when {
                outputs.any { it in WIRED_HEADPHONES } -> "wired"
                outputs.any { it in BLUETOOTH_AUDIO } -> "bluetooth"
                else -> "none"
            },
        )
    }

    /** 守护权限自检，供「我们」页展示。 */
    fun permissions(): Map<String, Any?> {
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        val notifications =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val location = context.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        return mapOf(
            "usageAccess" to hasUsagePermission(),
            "notifications" to notifications.areNotificationsEnabled(),
            "fineLocation" to isGranted(Manifest.permission.ACCESS_FINE_LOCATION),
            "coarseLocation" to isGranted(Manifest.permission.ACCESS_COARSE_LOCATION),
            "locationServiceEnabled" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                location.isLocationEnabled
            } else {
                location.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                    location.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
            },
            "ignoringBatteryOptimizations" to
                power.isIgnoringBatteryOptimizations(context.packageName),
        )
    }

    fun hasLocationPermission(): Boolean =
        isGranted(Manifest.permission.ACCESS_FINE_LOCATION) ||
            isGranted(Manifest.permission.ACCESS_COARSE_LOCATION)

    fun hasUsagePermission(): Boolean {
        val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName,
            )
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName,
            )
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun isGranted(permission: String) =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    companion object {
        const val SCREEN_OFF = "off"
        const val SCREEN_LOCKED = "locked"
        const val SCREEN_ON = "on"

        /** 先查近 3 小时，没有任何线索（长时间停留同一应用）再扩大到 24 小时。 */
        private val LOOKBACK_WINDOWS_MS = longArrayOf(3 * 3_600_000L, 24 * 3_600_000L)

        private val SYSTEM_OVERLAYS = setOf(
            "android",
            "com.android.systemui",
            "com.android.permissioncontroller",
            "com.google.android.permissioncontroller",
        )

        private val WIRED_HEADPHONES = setOf(
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            22, // TYPE_USB_HEADSET，API 26
        )

        // 系统不区分 A2DP 耳机与音箱，统一视为蓝牙音频。
        private val BLUETOOTH_AUDIO = setOf(
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            23, // TYPE_HEARING_AID，API 28
            26, // TYPE_BLE_HEADSET，API 31
        )
    }
}
