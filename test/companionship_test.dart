import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:love_time/models/presence_models.dart';
import 'package:love_time/utils/companionship.dart';

final _now = DateTime.utc(2026, 1, 1, 12);
const _point = LatLng(39.915, 116.404);

/// 约在 [_point] 以北 [meters] 米。
LatLng _north(double meters) => LatLng(39.915 + meters / 111195, 116.404);

const _exact = PresenceSettings(
  locationPrivacy: PrivacyLevel.exact,
  appPrivacy: PrivacyLevel.exact,
);

const _home = SemanticPlace(
  id: 'home',
  kind: PlaceKind.home,
  name: '家',
  point: _point,
);

Trip _trip({TripStatus status = TripStatus.active, DateTime? endedAt}) => Trip(
      id: 'trip-1',
      status: status,
      destination: '家',
      startedAt: _now,
      etaAt: _now.add(const Duration(minutes: 30)),
      endedAt: endedAt,
    );

void main() {
  group('默契同频', () {
    DevicePresence device({
      String package = 'tv.danmaku.bili',
      ScreenState screen = ScreenState.on,
      DateTime? at,
    }) =>
        DevicePresence(
          packageName: package,
          appName: '应用',
          screen: screen,
          sampledAt: at ?? _now,
        );

    /// 对方快照经由真实的脱敏与传输格式得到。
    PresenceSnapshot partner({
      PresenceSettings settings = _exact,
      DevicePresence? from,
      DateTime? updatedAt,
    }) =>
        PresenceSnapshot.fromWire({
          ...PresenceSnapshot.compose(settings: settings, device: from ?? device())
              .toWire(_now),
          'updatedAt': (updatedAt ?? _now).toIso8601String(),
        });

    bool sync({
      PresenceSettings settings = _exact,
      DevicePresence? mine,
      PresenceSnapshot? other,
    }) =>
        isInSync(
          settings: settings,
          device: mine ?? device(),
          partner: other ?? partner(),
          now: _now,
        );

    test('双方亮屏且包名相同时成立', () {
      expect(sync(), isTrue);
      expect(sync(mine: device(package: 'com.tencent.mm')), isFalse);
    });

    test('任一方息屏或锁屏不成立', () {
      for (final screen in [ScreenState.off, ScreenState.locked]) {
        expect(sync(mine: device(screen: screen)), isFalse);
        expect(sync(other: partner(from: device(screen: screen))), isFalse);
      }
    });

    test('任一方为模糊或隐藏粒度不成立', () {
      for (final level in [PrivacyLevel.fuzzy, PrivacyLevel.hidden]) {
        final settings = PresenceSettings(appPrivacy: level);
        expect(sync(settings: settings), isFalse);
        expect(sync(other: partner(settings: settings)), isFalse);
      }
    });

    test('任一方视为私密的应用不成立', () {
      final blocked = _exact.copyWith(blockedPackages: {'tv.danmaku.bili'});
      expect(sync(settings: blocked), isFalse);
      expect(sync(other: partner(settings: blocked)), isFalse);
      expect(
        sync(settings: blocked, other: partner(settings: blocked)),
        isFalse,
      );
    });

    test('对方暂停或任一方状态过期不成立', () {
      final old = _now.subtract(const Duration(minutes: 8));
      expect(
        sync(other: PresenceSnapshot(paused: true, updatedAt: _now)),
        isFalse,
      );
      expect(sync(other: partner(updatedAt: old)), isFalse);
      expect(sync(mine: device(at: old)), isFalse);
    });
  });

  group('距离判定', () {
    Proximity check({
      double meters = 0,
      double? mineAccuracy = 20,
      double? partnerAccuracy = 20,
      PresenceSettings settings = _exact,
      DateTime? fixAt,
      DateTime? updatedAt,
    }) =>
        proximityOf(
          settings: settings,
          mine: LocationFix(
            point: _point,
            accuracy: mineAccuracy,
            timestamp: fixAt ?? _now,
          ),
          partner: PresenceSnapshot(
            point: _north(meters),
            accuracy: partnerAccuracy,
            updatedAt: updatedAt ?? _now,
          ),
          now: _now,
        );

    test('计入双方误差', () {
      expect(check(meters: 150), Proximity.near);
      expect(check(meters: 180), Proximity.uncertain);
      expect(check(meters: 230), Proximity.uncertain);
      expect(check(meters: 250), Proximity.apart);
      expect(check(meters: 50, mineAccuracy: 180), Proximity.uncertain);
    });

    test('非精确、精度未知或过期的位置不作判断', () {
      final old = _now.subtract(const Duration(minutes: 8));
      for (final result in [
        check(settings: const PresenceSettings()),
        check(partnerAccuracy: 1000),
        check(partnerAccuracy: null),
        check(mineAccuracy: null),
        check(fixAt: old),
        check(updatedAt: old),
      ]) {
        expect(result, Proximity.unknown);
      }
    });
  });

  group('见面提示', () {
    /// 每分钟观察一次，返回首次提示的分钟数。
    int? run(EncounterTracker tracker, DateTime start, int minutes,
        [Proximity Function(int minute)? at]) {
      final before = tracker.memory.promptedAt;
      for (var i = 0; i <= minutes; i++) {
        tracker.observe(
            at?.call(i) ?? Proximity.near, start.add(Duration(minutes: i)));
        if (tracker.memory.promptedAt != before) return i;
      }
      return null;
    }

    test('连续满 15 分钟才提示，时间为见面开始时刻', () {
      final tracker = EncounterTracker();
      expect(run(tracker, _now, 14), isNull);
      tracker.observe(
          Proximity.near, _now.add(const Duration(minutes: 14, seconds: 59)));
      expect(tracker.memory.pending, isNull);
      tracker.observe(Proximity.near, _now.add(const Duration(minutes: 15)));
      expect(tracker.memory.pending, _now);
    });

    test('中途离开或失去位置会重新计时，短暂的误差不会', () {
      expect(
        run(EncounterTracker(), _now, 40,
            (i) => i == 10 ? Proximity.apart : Proximity.near),
        26,
      );
      expect(
        run(EncounterTracker(), _now, 40,
            (i) => i == 10 ? Proximity.unknown : Proximity.near),
        26,
      );
      expect(
        run(EncounterTracker(), _now, 40,
            (i) => i == 10 ? Proximity.uncertain : Proximity.near),
        15,
      );
    });

    test('观察中断后不把空白时间算作相伴', () {
      final tracker = EncounterTracker();
      tracker.observe(Proximity.near, _now);
      tracker.observe(Proximity.near, _now.add(const Duration(minutes: 20)));
      expect(tracker.memory.pending, isNull);
    });

    test('系统校时造成的微小回拨不会清零', () {
      final tracker = EncounterTracker();
      for (final seconds in [0, 300, 299, 600, 900]) {
        tracker.observe(Proximity.near, _now.add(Duration(seconds: seconds)));
      }
      expect(tracker.memory.pending, _now);
    });

    test('一直在一起不重复提示，离开且过了冷却才再次提示', () {
      var tracker = EncounterTracker();
      expect(run(tracker, _now, 20), 15);

      // 重启后仍在一起，即使过了冷却也不提示。
      EncounterTracker restart() => EncounterTracker(
          EncounterMemory.fromJson(tracker.memory.toJson()));
      tracker = restart();
      final nextDay = _now.add(const Duration(hours: 24));
      expect(run(tracker, nextDay, 60), isNull);

      // 误差造成的不确定不算离开。
      tracker.observe(
          Proximity.uncertain, nextDay.add(const Duration(minutes: 61)));
      expect(tracker.memory.departed, isFalse);
      tracker.observe(
          Proximity.apart, nextDay.add(const Duration(minutes: 62)));
      tracker = restart();
      expect(run(tracker, nextDay.add(const Duration(hours: 2)), 60), 15);
    });

    test('离开后很快再见面，冷却期内不提示', () {
      var tracker = EncounterTracker();
      run(tracker, _now, 20);
      tracker.observe(Proximity.apart, _now.add(const Duration(hours: 1)));
      tracker =
          EncounterTracker(EncounterMemory.fromJson(tracker.memory.toJson()));
      expect(run(tracker, _now.add(const Duration(hours: 2)), 60), isNull);
    });
  });

  group('回家护航', () {
    test('阶段由预计时间与更新时间推导', () {
      TripPhase? phase(int minute, int updated) => tripPhase(
            _trip(),
            updatedAt: _now.add(Duration(minutes: updated)),
            now: _now.add(Duration(minutes: minute)),
          );
      expect(phase(10, 10), TripPhase.ongoing);
      expect(phase(24, 10), TripPhase.ongoing);
      expect(phase(25, 10), TripPhase.lost);
      expect(phase(31, 30), TripPhase.overdue);
      expect(phase(600, 30), TripPhase.lost);
      expect(tripPhase(_trip(), now: _now), TripPhase.lost);
      expect(tripPhase(null, updatedAt: _now, now: _now), isNull);
    });

    test('失联与超时在任何时刻都不会显示为已到达', () {
      for (var minute = 0; minute < 3 * 24 * 60; minute += 7) {
        for (final updated in [0, minute]) {
          final now = _now.add(Duration(minutes: minute));
          final phase = tripPhase(
            _trip().withRemaining(0),
            updatedAt: _now.add(Duration(minutes: updated)),
            now: now,
          )!;
          expect(phase, isNot(TripPhase.arrived));
          for (final online in [true, false]) {
            final alert = tripAlertFor(_trip(), phase, const TripAlertMemory(),
                online: online);
            expect('${alert?.title}', isNot(contains('已到达')));
          }
        }
      }
    });

    test('终态保留 12 小时，对方离线也照常显示', () {
      for (final (status, expected) in [
        (TripStatus.arrived, TripPhase.arrived),
        (TripStatus.cancelled, TripPhase.cancelled),
      ]) {
        TripPhase? at(Duration after) => tripPhase(
              _trip(status: status, endedAt: _now),
              updatedAt: _now,
              now: _now.add(after),
            );
        expect(at(const Duration(hours: 11, minutes: 59)), expected);
        expect(at(const Duration(hours: 12)), isNull);
      }
    });

    test('通知按行程去重，恢复联系后不补发出发通知', () {
      TripAlert? alert(TripPhase phase, Set<String> sent, {String id = 'trip-1'}) =>
          tripAlertFor(_trip(), phase, TripAlertMemory(tripId: id, sent: sent),
              online: true);
      expect(alert(TripPhase.ongoing, {})!.key, 'started');
      expect(alert(TripPhase.ongoing, {'lost'}), isNull);
      expect(alert(TripPhase.overdue, {'overdue'}), isNull);
      expect(alert(TripPhase.overdue, {'overdue'}, id: 'other')!.key, 'overdue');
      expect(
        tripAlertFor(_trip(), TripPhase.lost, const TripAlertMemory(),
                online: false)!
            .key,
        'unreachable',
      );
    });

    test('到达要求定位新鲜、足够精确且晚于出发', () {
      final now = _now.add(const Duration(minutes: 20));
      bool arrived({double meters = 50, double? accuracy = 30, DateTime? at}) =>
          hasArrived(
            trip: _trip(),
            place: _home,
            fix: LocationFix(
              point: _north(meters),
              accuracy: accuracy,
              timestamp: at ?? now,
            ),
            now: now,
          );
      expect(arrived(), isTrue);
      expect(arrived(meters: 160), isFalse);
      expect(arrived(accuracy: 120), isFalse);
      expect(arrived(accuracy: null), isFalse);
      expect(arrived(at: now.subtract(const Duration(minutes: 3))), isFalse);
      expect(
        hasArrived(
          trip: _trip(),
          place: _home,
          fix: LocationFix(
            point: _point,
            accuracy: 10,
            timestamp: _now.subtract(const Duration(seconds: 30)),
          ),
          now: _now,
        ),
        isFalse,
      );
    });

    test('剩余距离取整到 100 米，边界抖动时保持不变', () {
      int? remaining(double meters, {int? previous, double accuracy = 20}) =>
          remainingMeters(
            place: _home,
            fix: LocationFix(
              point: _north(meters),
              accuracy: accuracy,
              timestamp: _now,
            ),
            now: _now,
            previous: previous,
          );
      expect(remaining(1234), 1200);
      expect(remaining(1260), 1300);
      expect(remaining(1260, previous: 1200), 1200);
      expect(remaining(1290, previous: 1200), 1300);
      expect(remaining(1234, accuracy: 800), isNull);
      expect(
        remainingMeters(place: _home, fix: null, now: _now, previous: 100),
        isNull,
      );
    });
  });

  group('行程传输格式', () {
    test('七个字段齐全且时间为 UTC，可往返解析', () {
      final wire = _trip().withRemaining(1200).toWire();
      expect(wire, {
        'id': 'trip-1',
        'status': 'active',
        'destination': '家',
        'startedAt': '2026-01-01T12:00:00.000Z',
        'etaAt': '2026-01-01T12:30:00.000Z',
        'remainingMeters': 1200,
        'endedAt': null,
      });
      expect(Trip.fromWire(wire), _trip().withRemaining(1200));
    });

    test('无行程时省略字段，暂停时不携带行程', () {
      expect(const PresenceSnapshot(battery: 1).toWire(_now),
          isNot(contains('trip')));
      expect(PresenceSnapshot(paused: true, trip: _trip()).toWire(_now),
          {'paused': true});
      expect(
        PresenceSnapshot.fromWire({
          'paused': true,
          'trip': _trip(status: TripStatus.arrived, endedAt: _now).toWire(),
          'updatedAt': _now.toIso8601String(),
        }).trip,
        isNull,
      );
    });

    test('无法识别的行程不影响其他内容', () {
      for (final trip in [
        false,
        {'id': 1},
        {..._trip().toWire(), 'status': 'teleported'},
      ]) {
        final snapshot = PresenceSnapshot.fromWire({
          'battery': 50,
          'trip': trip,
          'updatedAt': _now.toIso8601String(),
        });
        expect(snapshot.trip, isNull);
        expect(snapshot.battery, 50);
      }
    });
  });
}
