package com.ufomiao.love_time

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 通知栏陪伴看台：常驻静默通知展示 TA 的摘要，并按节奏采集本机微状态推给 Dart。
 *
 * 上报与定位由 Dart 侧完成；本服务负责保活、采集节奏和暂停开关。除 [collectExecutor] 外均在主线程运行。
 */
class CompanionForegroundService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private val collectExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private lateinit var collector: DevicePresenceCollector

    private var foreground = false
    private var locationType = false
    private var mode = MODE_NORMAL
    private var activeUntil = 0L
    private var title = DEFAULT_TITLE
    private var text = DEFAULT_TEXT
    private var lastState: Map<String, Any?>? = null

    private val tick = Runnable { refresh() }

    private val deviceReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = refresh()
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        collector = DevicePresenceCollector(this)
        createChannel()
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_POWER_CONNECTED)
            addAction(Intent.ACTION_POWER_DISCONNECTED)
            addAction(AudioManager.RINGER_MODE_CHANGED_ACTION)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(deviceReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(deviceReceiver, filter)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        intent?.getStringExtra(EXTRA_TITLE)?.let { title = it }
        intent?.getStringExtra(EXTRA_TEXT)?.let { text = it }
        when (intent?.action) {
            ACTION_PAUSE -> savePausedUntil(this, System.currentTimeMillis() + DEFAULT_PAUSE_MS)
            ACTION_RESUME -> savePausedUntil(this, 0L)
        }
        val isButton = intent?.action == ACTION_PAUSE || intent?.action == ACTION_RESUME
        if (!(isButton && foreground) && !enterForeground()) {
            stopSelf()
            return START_NOT_STICKY
        }
        refresh()
        // 进程被杀后 Dart 上报链路也随之消失，重启一个空壳服务只会显示虚假的「陪伴中」。
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        instance = null
        handler.removeCallbacksAndMessages(null)
        unregisterReceiver(deviceReceiver)
        collectExecutor.shutdownNow()
        PresenceChannel.emit(PresenceChannel.ON_STATE, state(this))
        PresenceEngine.releaseIfIdle()
        super.onDestroy()
    }

    /**
     * 进入前台并选择服务类型。Android 14+ 在未授权或处于后台时会拒绝 location 类型，
     * 此时降级为 specialUse，看台仍可用，只是后台定位受限。
     */
    fun enterForeground(): Boolean {
        val notification = buildNotification()
        val candidates = if (collector.hasLocationPermission()) listOf(true, false) else listOf(false)
        for (withLocation in candidates) {
            try {
                startForegroundCompat(notification, withLocation)
                foreground = true
                locationType = withLocation
                return true
            } catch (e: SecurityException) {
                Log.w(TAG, "前台服务类型被拒绝，location=$withLocation", e)
            } catch (e: IllegalStateException) {
                // 含 Android 12+ 的 ForegroundServiceStartNotAllowedException。
                Log.w(TAG, "系统不允许此刻启动前台服务", e)
                return false
            }
        }
        return false
    }

    private fun startForegroundCompat(notification: Notification, withLocation: Boolean) {
        val location = if (withLocation) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else 0
        when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> startForeground(
                NOTIFICATION_ID,
                notification,
                location or ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
                startForeground(NOTIFICATION_ID, notification, location)
            else -> startForeground(NOTIFICATION_ID, notification)
        }
    }

    fun updateSummary(newTitle: String?, newText: String?) {
        newTitle?.let { title = it }
        newText?.let { text = it }
        postNotification()
    }

    /** [MODE_ACTIVE] 到期自动回落，避免「对方已离开」信令丢失后一直高频采集。 */
    fun setMode(newMode: String, activeMs: Long) {
        mode = newMode
        activeUntil = if (newMode == MODE_ACTIVE) SystemClock.elapsedRealtime() + activeMs else 0L
        refresh()
    }

    /** 重新判定生效状态、按需更新通知、采集一次并安排下一次。 */
    fun refresh() {
        handler.removeCallbacks(tick)
        if (mode == MODE_ACTIVE && SystemClock.elapsedRealtime() >= activeUntil) mode = MODE_NORMAL

        val state = state(this)
        if (state != lastState) {
            lastState = state
            postNotification()
            PresenceChannel.emit(PresenceChannel.ON_STATE, state)
        }

        val pausedUntil = pausedUntil(this)
        if (pausedUntil > 0L) {
            handler.postDelayed(tick, pausedUntil - System.currentTimeMillis() + 50L)
            return
        }
        collect()
        // 息屏后停止轮询，由亮屏 / 解锁 / 充电广播唤醒。
        when (effectiveMode()) {
            MODE_ACTIVE -> handler.postDelayed(tick, ACTIVE_INTERVAL_MS)
            MODE_NORMAL -> handler.postDelayed(tick, NORMAL_INTERVAL_MS)
            MODE_SILENT -> handler.postDelayed(tick, SILENT_INTERVAL_MS)
        }
    }

    private fun collect() {
        collectExecutor.execute {
            val snapshot = try {
                collector.snapshot()
            } catch (e: RuntimeException) {
                Log.w(TAG, "采集设备状态失败", e)
                return@execute
            }
            handler.post {
                // 采集期间用户可能刚点了暂停或停止，此时丢弃结果。
                if (instance === this && pausedUntil(this) == 0L) {
                    PresenceChannel.emit(PresenceChannel.ON_PRESENCE, snapshot)
                }
            }
        }
    }

    private fun effectiveMode(): String = when {
        pausedUntil(this) > 0L -> MODE_PAUSED
        !collector.isInteractive() -> MODE_SLEEP
        else -> mode
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID, "陪伴看台", NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "常驻展示 TA 的状态摘要"
            setShowBadge(false)
            setSound(null, null)
            enableVibration(false)
        }
        notificationManager().createNotificationChannel(channel)
    }

    private fun postNotification() {
        if (foreground) notificationManager().notify(NOTIFICATION_ID, buildNotification())
    }

    private fun buildNotification(): Notification {
        val paused = pausedUntil(this) > 0L
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            flags,
        )
        val toggle = PendingIntent.getService(
            this,
            0,
            Intent(this, CompanionForegroundService::class.java)
                .setAction(if (paused) ACTION_RESUME else ACTION_PAUSE),
            flags,
        )
        return builder
            .setSmallIcon(android.R.drawable.ic_menu_mylocation)
            .setContentTitle(title)
            .setContentText(if (paused) "已暂停分享我的状态 · $text" else text)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(
                        this,
                        if (paused) {
                            android.R.drawable.ic_media_play
                        } else {
                            android.R.drawable.ic_media_pause
                        },
                    ),
                    if (paused) "恢复分享" else "暂停 1 小时",
                    toggle,
                ).build(),
            )
            .build()
    }

    private fun notificationManager() =
        getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    companion object {
        private const val TAG = "CompanionService"
        private const val CHANNEL_ID = "companion_dashboard"
        // 远离纪念日提醒使用的通知 ID 区间中常见的小整数。
        private const val NOTIFICATION_ID = 0x7DA7D21F

        private const val ACTION_PAUSE = "com.ufomiao.love_time.companion.PAUSE"
        private const val ACTION_RESUME = "com.ufomiao.love_time.companion.RESUME"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"

        private const val DEFAULT_TITLE = "时光 · 陪伴看台"
        private const val DEFAULT_TEXT = "正在等待 TA 的消息"

        /** 可由 Dart 设置的节奏。 */
        const val MODE_NORMAL = "normal"
        const val MODE_ACTIVE = "active"
        const val MODE_SILENT = "silent"
        val REQUESTABLE_MODES = setOf(MODE_NORMAL, MODE_ACTIVE, MODE_SILENT)

        /** 仅作为生效状态出现。 */
        private const val MODE_SLEEP = "sleep"
        private const val MODE_PAUSED = "paused"
        private const val MODE_STOPPED = "stopped"

        private const val ACTIVE_INTERVAL_MS = 10_000L
        private const val NORMAL_INTERVAL_MS = 60_000L
        private const val SILENT_INTERVAL_MS = 5 * 60_000L

        const val DEFAULT_ACTIVE_MS = 2 * 60_000L
        const val DEFAULT_PAUSE_MS = 60 * 60_000L

        private const val PREFS = "companion_service"
        private const val KEY_PAUSED_UNTIL = "paused_until"

        var instance: CompanionForegroundService? = null
            private set

        /** 返回系统是否接受了启动请求；应用在后台时 Android 12+ 会拒绝。 */
        fun start(context: Context, title: String?, text: String?): Boolean {
            val intent = Intent(context, CompanionForegroundService::class.java)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_TEXT, text)
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (e: IllegalStateException) {
                Log.w(TAG, "启动陪伴看台被系统拒绝", e)
                false
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, CompanionForegroundService::class.java))
        }

        fun setPausedUntil(context: Context, untilMs: Long) {
            savePausedUntil(context, untilMs)
            val service = instance
            if (service != null) {
                service.refresh()
            } else {
                PresenceChannel.emit(PresenceChannel.ON_STATE, state(context))
            }
        }

        /** 暂停截止时间，未暂停返回 0。持久化保存，重启应用后仍然有效。 */
        fun pausedUntil(context: Context): Long {
            val until = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getLong(KEY_PAUSED_UNTIL, 0L)
            return if (until > System.currentTimeMillis()) until else 0L
        }

        private fun savePausedUntil(context: Context, untilMs: Long) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit()
                .putLong(KEY_PAUSED_UNTIL, untilMs)
                .apply()
        }

        fun state(context: Context): Map<String, Any?> {
            val service = instance
            val pausedUntil = pausedUntil(context)
            return mapOf(
                "running" to (service != null),
                "mode" to (service?.mode ?: MODE_NORMAL),
                "effectiveMode" to (service?.effectiveMode() ?: MODE_STOPPED),
                "paused" to (pausedUntil > 0L),
                "pausedUntil" to pausedUntil.takeIf { it > 0L },
                "backgroundLocation" to (service?.locationType ?: false),
            )
        }
    }
}
