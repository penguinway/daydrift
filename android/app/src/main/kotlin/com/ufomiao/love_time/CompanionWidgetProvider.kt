package com.ufomiao.love_time

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.text.SpannableString
import android.text.Spanned
import android.text.style.RelativeSizeSpan
import android.view.View
import android.widget.RemoteViews
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.concurrent.Executors
import kotlin.math.abs

/**
 * 4x2 桌面小组件。只读取 [WidgetStore] 中最后一份数据，不依赖 Flutter 进程；
 * 天数与是否过期都在渲染时按当前时间计算，并预约下一次会变化的时刻重绘。
 */
class CompanionWidgetProvider : AppWidgetProvider() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            ACTION_REFRESH, Intent.ACTION_TIME_CHANGED, Intent.ACTION_TIMEZONE_CHANGED ->
                refresh(context)
            else -> super.onReceive(context, intent)
        }
    }

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) =
        refresh(context)

    override fun onDisabled(context: Context) {
        context.getSystemService(AlarmManager::class.java)?.cancel(refreshIntent(context))
    }

    companion object {
        private const val ACTION_REFRESH = "com.ufomiao.love_time.widget.REFRESH"
        private const val STALE_MS = 30 * 60_000L

        /** Android 12+ 非精确闹钟允许的最小窗口。 */
        private const val ALARM_WINDOW_MS = 10 * 60_000L

        /**
         * 系统广播在主线程、通道更新在后台线程调用。读取与绘制必须整体互斥，
         * 否则先读到旧数据的一方可能最后绘制，让解绑后的伴侣数据重新出现。
         */
        @Synchronized
        fun refresh(context: Context) {
            val manager: AppWidgetManager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(
                ComponentName(context, CompanionWidgetProvider::class.java),
            )
            if (ids.isEmpty()) return
            val data = WidgetStore.load(context)
            val now = System.currentTimeMillis()
            manager.updateAppWidget(ids, render(context, data, now))
            scheduleNext(context, data, now)
        }

        private fun render(context: Context, data: WidgetData, now: Long): RemoteViews =
            RemoteViews(context.packageName, R.layout.companion_widget).apply {
                setOnClickPendingIntent(R.id.companion_widget_root, openNowIntent(context))
                renderPartner(context, data, now)
                renderEvent(context, data, now)
            }

        private fun RemoteViews.renderPartner(context: Context, data: WidgetData, now: Long) {
            val hasPartnerData = data.paired == true && (data.paused || data.status != null)
            setTextViewText(
                R.id.companion_widget_status,
                when {
                    data.paired == null -> context.getString(R.string.companion_widget_empty)
                    !data.paired -> context.getString(R.string.companion_widget_unpaired)
                    data.paused -> context.getString(R.string.companion_widget_paused)
                    else -> data.status ?: context.getString(R.string.companion_widget_waiting)
                },
            )
            setOptionalText(
                R.id.companion_widget_distance,
                data.distance.takeIf { hasPartnerData && !data.paused },
            )
            // 没有更新时间就无法证明内容仍然有效，按过期处理。
            val stale = data.updatedAt == null || now - data.updatedAt > STALE_MS
            setViewVisibility(
                R.id.companion_widget_expired,
                if (hasPartnerData && stale) View.VISIBLE else View.GONE,
            )
            setOptionalText(
                R.id.companion_widget_updated,
                when {
                    data.paired == null -> context.getString(R.string.companion_widget_empty_hint)
                    !data.paired -> context.getString(R.string.companion_widget_unpaired_hint)
                    !hasPartnerData -> null
                    else -> data.updatedAt?.let {
                        context.getString(R.string.companion_widget_updated, formatTime(it, now))
                    }
                },
            )
        }

        private fun RemoteViews.renderEvent(context: Context, data: WidgetData, now: Long) {
            val date = data.eventDate
            if (date == null) {
                setTextViewText(
                    R.id.companion_widget_event_title,
                    context.getString(R.string.companion_widget_no_event),
                )
                setViewVisibility(R.id.companion_widget_event_prefix, View.GONE)
                setViewVisibility(R.id.companion_widget_event_days, View.GONE)
                return
            }
            val days = ChronoUnit.DAYS.between(date, localDate(now))
            setTextViewText(R.id.companion_widget_event_title, data.eventTitle)
            setOptionalText(
                R.id.companion_widget_event_prefix,
                context.getString(
                    when {
                        days == 0L -> R.string.companion_widget_event_is
                        days > 0 -> R.string.companion_widget_event_since
                        else -> R.string.companion_widget_event_until
                    },
                ),
            )
            setOptionalText(
                R.id.companion_widget_event_days,
                if (days == 0L) {
                    context.getString(R.string.companion_widget_event_today)
                } else {
                    val text = context.getString(R.string.companion_widget_event_days, abs(days))
                    SpannableString(text).apply {
                        val unit = abs(days).toString().length
                        setSpan(
                            RelativeSizeSpan(0.45f), unit, length,
                            Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
                        )
                    }
                },
            )
        }

        private fun RemoteViews.setOptionalText(id: Int, text: CharSequence?) {
            setTextViewText(id, text)
            setViewVisibility(id, if (text == null) View.GONE else View.VISIBLE)
        }

        private fun formatTime(epochMs: Long, now: Long): String {
            val time = Instant.ofEpochMilli(epochMs).atZone(ZoneId.systemDefault())
            val pattern = if (time.toLocalDate() == localDate(now)) "HH:mm" else "M月d日 HH:mm"
            return time.format(DateTimeFormatter.ofPattern(pattern))
        }

        private fun localDate(epochMs: Long): LocalDate =
            Instant.ofEpochMilli(epochMs).atZone(ZoneId.systemDefault()).toLocalDate()

        /**
         * 在跨天或状态过期时重绘。不唤醒设备：熄屏时没人看，亮屏后系统会立即补发。
         * 重启后闹钟丢失，由系统发送的 APPWIDGET_UPDATE 重新预约。
         */
        private fun scheduleNext(context: Context, data: WidgetData, now: Long) {
            val midnight = localDate(now).plusDays(1)
                .atStartOfDay(ZoneId.systemDefault()).toInstant().toEpochMilli()
            val staleAt = data.updatedAt?.let { it + STALE_MS + 1 }?.takeIf { it > now }
            context.getSystemService(AlarmManager::class.java)?.setWindow(
                AlarmManager.RTC,
                minOf(midnight, staleAt ?: midnight),
                ALARM_WINDOW_MS,
                refreshIntent(context),
            )
        }

        private fun refreshIntent(context: Context): PendingIntent = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, CompanionWidgetProvider::class.java).setAction(ACTION_REFRESH),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        private fun openNowIntent(context: Context): PendingIntent = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .setAction(HomeWidgetChannel.ACTION_OPEN_NOW)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}

/** [paired] 为 null 表示应用还没有写入过数据。 */
internal data class WidgetData(
    val paired: Boolean?,
    val paused: Boolean,
    val status: String?,
    val distance: String?,
    val updatedAt: Long?,
    val eventTitle: String?,
    val eventDate: LocalDate?,
)

/** 小组件最后一份数据。只保存展示所需的文案与时间，不接收也不保存坐标。 */
internal object WidgetStore {
    private const val PREFS = "companion_widget"
    private const val PAIRED = "paired"
    private const val PAUSED = "paused"
    private const val STATUS = "partnerStatus"
    private const val DISTANCE = "distanceText"
    private const val UPDATED_AT = "updatedAt"
    private const val EVENT_TITLE = "eventTitle"
    private const val EVENT_DATE = "eventDate"

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun load(context: Context): WidgetData = with(prefs(context)) {
        WidgetData(
            paired = if (contains(PAIRED)) getBoolean(PAIRED, false) else null,
            paused = getBoolean(PAUSED, false),
            status = getString(STATUS, null),
            distance = getString(DISTANCE, null),
            updatedAt = if (contains(UPDATED_AT)) getLong(UPDATED_AT, 0L) else null,
            eventTitle = getString(EVENT_TITLE, null),
            eventDate = getString(EVENT_DATE, null)
                ?.let { runCatching { LocalDate.parse(it) }.getOrNull() },
        )
    }

    /** 整份替换，缺省字段随之清除。 */
    fun save(context: Context, call: MethodCall): Boolean {
        val editor = prefs(context).edit().clear()
            .putBoolean(PAIRED, call.argument<Boolean>(PAIRED) ?: false)
            .putBoolean(PAUSED, call.argument<Boolean>(PAUSED) ?: false)
        for (key in listOf(STATUS, DISTANCE, EVENT_TITLE, EVENT_DATE)) {
            call.argument<String>(key)?.let { editor.putString(key, it) }
        }
        // 对方时钟偏快时不让「未来」的时间推迟过期判定。
        call.argument<Number>(UPDATED_AT)?.let {
            editor.putLong(UPDATED_AT, minOf(it.toLong(), System.currentTimeMillis()))
        }
        return editor.commit()
    }

    /** 同步落盘，返回时磁盘上已没有伴侣数据；纪念日属于本机，予以保留。 */
    fun clearPartner(context: Context): Boolean = prefs(context).edit()
        .putBoolean(PAIRED, false)
        .remove(PAUSED)
        .remove(STATUS)
        .remove(DISTANCE)
        .remove(UPDATED_AT)
        .commit()
}

/**
 * 小组件通道。落盘与重绘在单线程后台按调用顺序执行，完成后才回到主线程答复；
 * 打开请求只在主线程读写。
 *
 * Dart → 原生：update(数据)、clearPartner、consumeOpenNow。
 * 原生 → Dart：onOpenNow，仅提示有待处理的打开请求，Dart 再用 consumeOpenNow 取走，
 * 因此冷启动时提示丢失或重复都不会漏掉或重复跳转。
 */
internal object HomeWidgetChannel {
    const val ACTION_OPEN_NOW = "com.ufomiao.love_time.widget.OPEN_NOW"

    private const val NAME = "com.ufomiao.love_time/widget"

    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private var channel: MethodChannel? = null
    private var openNowPending = false

    fun attach(context: Context, messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, NAME).apply {
            setMethodCallHandler { call, result -> handle(context, call, result) }
        }
    }

    fun detach() {
        channel = null
        openNowPending = false
    }

    /** 记录来自小组件的启动；其他来源的 Intent 忽略。 */
    fun onIntent(intent: Intent?) {
        if (intent?.action != ACTION_OPEN_NOW) return
        openNowPending = true
        channel?.invokeMethod("onOpenNow", null)
    }

    private fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "update" -> store(context, result) { WidgetStore.save(context, call) }
            "clearPartner" -> store(context, result) { WidgetStore.clearPartner(context) }
            "consumeOpenNow" -> {
                result.success(openNowPending)
                openNowPending = false
            }
            else -> result.notImplemented()
        }
    }

    private fun store(context: Context, result: MethodChannel.Result, write: () -> Boolean) {
        executor.execute {
            val outcome = runCatching {
                write().also { CompanionWidgetProvider.refresh(context) }
            }
            main.post {
                outcome.fold(
                    onSuccess = result::success,
                    onFailure = { result.error("widget_failed", it.message, null) },
                )
            }
        }
    }
}
