import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/event_model.dart';
import '../models/presence_models.dart';
import '../screens/home_screen.dart' show todayProvider;
import '../services/home_widget_service.dart';
import '../services/location_engine.dart';
import '../utils/date_calculator.dart';
import 'events_provider.dart';
import 'presence_provider.dart';

final homeWidgetServiceProvider = Provider((ref) {
  final service = HomeWidgetService();
  ref.onDispose(service.dispose);
  return service;
});

/// 推送失败后的重试间隔。
final homeWidgetRetryProvider = Provider((_) => const Duration(seconds: 30));

/// 把伴侣状态与最近的纪念日推送到桌面小组件，启动时读取一次即持续生效。
///
/// 界面销毁、仅由看台保活引擎时不再有帧，而 Riverpod 靠帧来重算 watch 的依赖。
/// 因此这里只用 listen：数据源一变化就同步回调，不经过界面。
final homeWidgetProvider = Provider<void>((ref) {
  final pusher = _HomeWidgetPusher(
    ref.read(homeWidgetServiceProvider),
    retryAfter: ref.read(homeWidgetRetryProvider),
    today: ref.read(todayProvider),
  );
  ref.onDispose(pusher.dispose);
  ref.listen(todayProvider, (_, today) => pusher.onToday(today));
  ref.listen(eventsProvider, (_, next) {
    // 读取失败时不阻塞伴侣状态，只是没有纪念日可显示。
    if (next.hasValue || next.hasError) {
      pusher.onEvents(next.valueOrNull ?? const []);
    }
  }, fireImmediately: true);
  ref.listen(presenceProvider, (_, next) {
    if (next.valueOrNull case final state?) pusher.onPresence(state);
  }, fireImmediately: true);
});

/// 最近的纪念日：下一个重要日子（倒数日当天、整百天或周年）来得最早的那个。
EventModel? nearestEvent(Iterable<EventModel> events, DateTime today) {
  EventModel? nearest;
  var nearestDays = 0;
  for (final event in events) {
    final days =
        DateCalculator.nextMilestone(event.date, now: today).daysRemaining;
    if (nearest == null || days < nearestDays) {
      nearest = event;
      nearestDays = days;
    }
  }
  return nearest;
}

/// 小组件内容。距离与「此刻」页的显示一致，不含坐标。
HomeWidgetData composeHomeWidget(PresenceState state, EventModel? event) {
  final partner = state.partner;
  final meters = state.distanceMeters;
  return HomeWidgetData(
    paired: state.isPaired,
    paused: partner?.paused ?? false,
    partnerStatus: partner?.summary,
    distanceText: meters == null
        ? null
        : formatDistance(
            meters,
            uncertainty:
                (state.myFix?.accuracy ?? 0) + (partner?.accuracy ?? 0),
          ),
    updatedAt: partner?.updatedAt,
    eventTitle: event?.name,
    eventDate: event?.date,
  );
}

/// 逐个推送，只保留最新内容；解绑清除总是先于其后的更新。
class _HomeWidgetPusher {
  _HomeWidgetPusher(
    this._service, {
    required this.retryAfter,
    required DateTime today,
  }) : _today = today;

  final HomeWidgetService _service;
  final Duration retryAfter;

  DateTime _today;
  List<EventModel>? _events;
  PresenceState? _presence;

  HomeWidgetData? _wanted;
  HomeWidgetData? _sent;
  bool _clearNeeded = false;

  bool _busy = false;
  bool _disposed = false;
  Timer? _retry;

  void onToday(DateTime today) {
    _today = today;
    _refresh();
  }

  void onEvents(List<EventModel> events) {
    _events = events;
    _refresh();
  }

  void onPresence(PresenceState state) {
    final before = _presence?.partnerId;
    _presence = state;
    if (before != null && before != state.partnerId) {
      // 旧对象的内容不能再推送，也不等待纪念日加载。
      _clearNeeded = true;
      _wanted = null;
    }
    _refresh();
  }

  void _refresh() {
    final state = _presence;
    final events = _events;
    // 纪念日尚未加载时不推送，否则会抹掉小组件上已有的纪念日。
    if (state != null && events != null) {
      final next = composeHomeWidget(state, nearestEvent(events, _today));
      if (!_keepsLast(state)) _wanted = next;
    }
    unawaited(_flush());
  }

  /// 刚启动且还没连上服务器时，保留小组件上次的内容，它自带更新时间与过期标记。
  bool _keepsLast(PresenceState state) {
    if (_sent != null || _wanted != null || _clearNeeded) return false;
    return state.isPaired &&
        state.partner == null &&
        state.connection != SyncConnection.online;
  }

  Future<void> _flush() async {
    if (_busy) return;
    _busy = true;
    _retry?.cancel();
    var ok = true;
    while (ok && !_disposed) {
      final data = _wanted;
      if (_clearNeeded) {
        _clearNeeded = false;
        _sent = null;
        ok = await _service.clearPartner();
        if (!ok) _clearNeeded = true;
      } else if (data != null && data != _sent) {
        ok = await _service.update(data);
        if (ok) _sent = data;
      } else {
        break;
      }
    }
    _busy = false;
    if (!ok && !_disposed) {
      _retry = Timer(retryAfter, () => unawaited(_flush()));
    }
  }

  void dispose() {
    _disposed = true;
    _retry?.cancel();
  }
}
