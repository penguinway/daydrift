import 'dart:math' as math;

import '../models/presence_models.dart';
import '../services/location_engine.dart';

/// 默契同频、见面提示与回家护航的判定规则。全部为本机计算，时间由调用方传入。

/// 对方快照的有效期：5 分钟心跳，加上采集间隔与网络延迟的余量。
const snapshotFreshness = Duration(minutes: 7);

/// 本机定位的有效期，正常节奏为 1 分钟。
const fixFreshness = Duration(minutes: 5);

/// 达到或超过此值的精度视为模糊位置，与 [PresenceSnapshot.compose] 的网格精度一致。
const coarseAccuracyMeters = 1000.0;

/// [at] 是否在 [limit] 之内；明显晚于 [now] 的时间同样不可信。
bool isFresh(DateTime? at, DateTime now, Duration limit) =>
    at != null && now.difference(at).abs() <= limit;

// === 默契同频 ===

/// 双方是否正亮屏使用同一个应用。
///
/// 只比较双方实际会分享的包名：模糊、隐藏和私密应用都不含包名，因此不成立。
bool isInSync({
  required PresenceSettings settings,
  required DevicePresence? device,
  required PresenceSnapshot? partner,
  required DateTime now,
}) {
  if (device == null || partner == null || partner.paused) return false;
  if (!isFresh(device.sampledAt, now, snapshotFreshness) ||
      !isFresh(partner.updatedAt, now, snapshotFreshness)) {
    return false;
  }
  final mine = PresenceSnapshot.compose(settings: settings, device: device);
  bool lit(PresenceSnapshot s) => s.screenOn == true && s.locked != true;
  return mine.packageName != null &&
      mine.packageName == partner.packageName &&
      lit(mine) &&
      lit(partner);
}

// === 见面提示 ===

enum Proximity {
  /// 计入双方误差后仍在范围内。
  near,

  /// 位置有效，但误差使结果无法确定。
  uncertain,

  /// 计入双方误差后仍在范围外。
  apart,

  /// 任一方没有新鲜的精确位置。
  unknown,
}

const encounterRadiusMeters = 200.0;

Proximity proximityOf({
  required PresenceSettings settings,
  required LocationFix? mine,
  required PresenceSnapshot? partner,
  required DateTime now,
}) {
  final point = partner?.point;
  if (settings.locationPrivacy != PrivacyLevel.exact ||
      mine == null ||
      partner == null ||
      point == null ||
      partner.paused ||
      !isFresh(mine.timestamp, now, fixFreshness) ||
      !isFresh(partner.updatedAt, now, snapshotFreshness) ||
      !_precise(mine.accuracy) ||
      !_precise(partner.accuracy)) {
    return Proximity.unknown;
  }
  final distance = distanceBetween(mine.point, point);
  final error = mine.accuracy! + partner.accuracy!;
  if (distance + error <= encounterRadiusMeters) return Proximity.near;
  if (distance - error > encounterRadiusMeters) return Proximity.apart;
  return Proximity.uncertain;
}

bool _precise(double? accuracy) =>
    accuracy != null && accuracy >= 0 && accuracy < coarseAccuracyMeters;

/// 累计相伴时长并决定何时提示见面。
class EncounterTracker {
  EncounterTracker([this.memory = const EncounterMemory()]);

  static const requiredStay = Duration(minutes: 15);
  static const cooldown = Duration(hours: 12);

  EncounterMemory memory;
  DateTime? _nearSince;
  DateTime? _lastNearAt;

  /// 记录一次观察，返回 [memory] 是否变化。
  bool observe(Proximity proximity, DateTime now) {
    final last = _lastNearAt;
    // 观察中断（如进程被挂起）或时钟大幅跳变后，不能假定期间一直在一起。
    // 系统校时造成的微小回拨不算中断。
    final broken =
        last == null || now.difference(last).abs() > snapshotFreshness;
    switch (proximity) {
      case Proximity.unknown:
        _nearSince = _lastNearAt = null;
      case Proximity.apart:
        _nearSince = _lastNearAt = null;
        if (memory.departed) return false;
        memory = EncounterMemory(
          promptedAt: memory.promptedAt,
          pending: memory.pending,
        );
        return true;
      case Proximity.uncertain:
        if (broken) _nearSince = _lastNearAt = null;
      case Proximity.near:
        if (broken) _nearSince = now;
        _lastNearAt = now;
        final since = _nearSince!;
        final prompted = memory.promptedAt;
        if (!memory.departed ||
            now.difference(since) < requiredStay ||
            (prompted != null && now.difference(prompted).abs() < cooldown)) {
          return false;
        }
        memory =
            EncounterMemory(promptedAt: now, departed: false, pending: since);
        return true;
    }
    return false;
  }
}

// === 回家护航 ===

/// 结束的行程保留多久，供离线的对方查看。
const tripRetention = Duration(hours: 12);

/// 对方多久没有更新视为失去联系。
const tripLostAfter = Duration(minutes: 15);

/// 到达判定要求的最差精度。
const _arrivalAccuracyMeters = 100.0;

/// 精度差于此值时不给出剩余距离。
const _remainingAccuracyMeters = 500.0;

const _remainingStep = 100;

/// 行程阶段。[updatedAt] 为行程主人最近一次更新的时间。
///
/// 只有主人明确上报过到达才会是 [TripPhase.arrived]，超时与失联都不会推导为到达。
TripPhase? tripPhase(Trip? trip, {DateTime? updatedAt, required DateTime now}) {
  if (trip == null) return null;
  if (!trip.isActive) {
    if (isTripExpired(trip, now, fallback: updatedAt)) return null;
    return trip.status == TripStatus.arrived
        ? TripPhase.arrived
        : TripPhase.cancelled;
  }
  if (updatedAt == null || now.difference(updatedAt) >= tripLostAfter) {
    return TripPhase.lost;
  }
  return now.isAfter(trip.etaAt) ? TripPhase.overdue : TripPhase.ongoing;
}

/// 已结束的行程是否超过保留期。
bool isTripExpired(Trip trip, DateTime now, {DateTime? fallback}) {
  if (trip.isActive) return false;
  final endedAt = trip.endedAt ?? fallback ?? trip.startedAt;
  return now.difference(endedAt) >= tripRetention;
}

/// 定位新鲜、晚于出发且足够精确时，才据此判断到达。
bool hasArrived({
  required Trip trip,
  required SemanticPlace place,
  required LocationFix fix,
  required DateTime now,
}) {
  final accuracy = fix.accuracy;
  return trip.isActive &&
      isFresh(fix.timestamp, now, const Duration(minutes: 2)) &&
      !fix.timestamp.isBefore(trip.startedAt) &&
      accuracy != null &&
      accuracy <= math.min(_arrivalAccuracyMeters, place.radiusMeters) &&
      distanceBetween(fix.point, place.point) <= place.radiusMeters;
}

/// 取整到 100 米的剩余距离，定位过期或过于粗略时为 null。
///
/// 在取整边界附近沿用 [previous]，避免定位抖动造成反复上报。
int? remainingMeters({
  required SemanticPlace place,
  required LocationFix? fix,
  required DateTime now,
  int? previous,
}) {
  if (fix == null || !isFresh(fix.timestamp, now, fixFreshness)) return null;
  final accuracy = fix.accuracy;
  if (accuracy == null || accuracy > _remainingAccuracyMeters) return null;
  final distance = distanceBetween(fix.point, place.point);
  if (previous != null && (distance - previous).abs() <= _remainingStep * 0.75) {
    return previous;
  }
  return (distance / _remainingStep).round() * _remainingStep;
}

/// 发给守护方的一条本地通知。
class TripAlert {
  const TripAlert(this.key, this.title, this.body, {this.confirm = false});

  /// 同一行程内按 [key] 去重。
  final String key;
  final String title;
  final String body;

  /// 是否需要持续一段时间才发送，避免刚从休眠恢复、新快照尚未到达时误报。
  final bool confirm;
}

/// 对方行程当前应当发出的通知，没有则为 null。[online] 为本机是否连着服务器。
TripAlert? tripAlertFor(
  Trip trip,
  TripPhase phase,
  TripAlertMemory memory, {
  required bool online,
}) {
  final sent = memory.tripId == trip.id ? memory.sent : const <String>{};
  final place = '「${trip.destination}」';
  final alert = switch (phase) {
    // 出发提醒只在最初有意义，恢复联系后不再补发。
    TripPhase.ongoing when sent.isEmpty => TripAlert(
        'started', 'TA 出发去$place了', '预计 ${_clockText(trip.etaAt)} 到达'),
    TripPhase.ongoing => null,
    TripPhase.overdue => TripAlert('overdue', 'TA 还没有到$place',
        '已经超过预计的 ${_clockText(trip.etaAt)}，联系一下 TA 吧',
        confirm: true),
    TripPhase.lost when online => TripAlert('lost', '暂时联系不上 TA',
        '前往$place途中，超过 ${tripLostAfter.inMinutes} 分钟没有收到更新，尚未确认到达',
        confirm: true),
    TripPhase.lost => const TripAlert('unreachable', '暂时看不到 TA 的行程',
        '这台手机没有连上服务器，请检查网络',
        confirm: true),
    TripPhase.arrived => TripAlert(
        'arrived',
        'TA 已到达$place',
        trip.endedAt == null
            ? '可以放心了'
            : '${_clockText(trip.endedAt!)} 到达，可以放心了'),
    TripPhase.cancelled =>
      TripAlert('cancelled', 'TA 结束了行程', '前往$place的护航已取消，未确认到达'),
  };
  return alert == null || sent.contains(alert.key) ? null : alert;
}

String _clockText(DateTime time) {
  final local = time.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.hour)}:${two(local.minute)}';
}
