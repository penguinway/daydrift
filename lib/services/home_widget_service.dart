import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 桌面小组件要展示的内容。只有文案与时间，不含坐标。
@immutable
class HomeWidgetData {
  const HomeWidgetData({
    this.partnerStatus,
    this.distanceText,
    this.updatedAt,
    this.paired = false,
    this.paused = false,
    this.eventTitle,
    this.eventDate,
  });

  /// TA 的状态文案；为 null 表示已配对但还没有收到消息。
  final String? partnerStatus;
  final String? distanceText;

  /// TA 的状态更新时间，超过 30 分钟由原生侧标明已过期。
  final DateTime? updatedAt;
  final bool paired;

  /// TA 是否暂停了分享。不是本机的暂停：那不影响 TA 的状态是否可见。
  final bool paused;

  /// 最近的纪念日。只传日期，天数由原生侧按当天计算，进程不在时跨天也正确。
  final String? eventTitle;
  final DateTime? eventDate;

  /// 通道参数。未配对时不带任何伴侣数据，暂停时不带状态与距离，避免旧内容落盘。
  Map<String, Object?> toMap() {
    final visible = paired && !paused;
    final hasEvent = eventTitle != null && eventDate != null;
    return {
      'paired': paired,
      'paused': paired && paused,
      'partnerStatus': visible ? partnerStatus : null,
      'distanceText': visible ? distanceText : null,
      'updatedAt': paired ? updatedAt?.millisecondsSinceEpoch : null,
      'eventTitle': hasEvent ? eventTitle : null,
      'eventDate': hasEvent ? _isoDate(eventDate!) : null,
    };
  }

  static String _isoDate(DateTime date) =>
      '${'${date.year}'.padLeft(4, '0')}-${'${date.month}'.padLeft(2, '0')}-'
      '${'${date.day}'.padLeft(2, '0')}';

  @override
  bool operator ==(Object other) =>
      other is HomeWidgetData && mapEquals(other.toMap(), toMap());

  @override
  int get hashCode => Object.hashAll(toMap().values);
}

/// Android 桌面小组件。全应用共用一个实例。
class HomeWidgetService {
  HomeWidgetService() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onOpenNow') await _forwardOpenNow();
    });
  }

  static const _channel = MethodChannel('com.ufomiao.love_time/widget');

  late final _openNow =
      StreamController<void>.broadcast(onListen: _forwardOpenNow);

  /// 用户点按小组件、要求打开「此刻」。开始监听时会补发冷启动的请求，每次点按只触发一次。
  Stream<void> get openNowRequests => _openNow.stream;

  /// 读取并清除待处理的打开请求，可用于决定启动时的首个页签。
  ///
  /// 与 [openNowRequests] 共用同一个请求，被其中一方取走后另一方不再收到。
  Future<bool> consumeOpenNow() => _invoke('consumeOpenNow');

  /// 替换小组件的全部内容，返回是否已保存。
  Future<bool> update(HomeWidgetData data) => _invoke('update', data.toMap());

  /// 解绑时调用：立即清除已保存的伴侣数据，保留纪念日。返回是否已清除。
  Future<bool> clearPartner() => _invoke('clearPartner');

  void dispose() {
    _channel.setMethodCallHandler(null);
    _openNow.close();
  }

  /// 没有监听者时不取走，请求留在原生侧等待读取。
  Future<void> _forwardOpenNow() async {
    if (!_openNow.hasListener || !await consumeOpenNow()) return;
    if (!_openNow.isClosed) _openNow.add(null);
  }

  /// 小组件是附属功能，通道不可用或出错时返回 false，不影响主流程。
  Future<bool> _invoke(String method, [Map<String, Object?>? arguments]) async {
    try {
      return await _channel.invokeMethod<bool>(method, arguments) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      debugPrint('小组件通道 $method 失败：${e.message}');
      return false;
    }
  }
}
