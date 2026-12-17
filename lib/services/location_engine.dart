import 'dart:math' as math;

import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

import '../models/presence_models.dart';

/// 定位节奏。对方正在查看时升为 [active]。
enum LocationRate { normal, active }

/// 定位引擎抽象。无论底层 SDK 使用什么坐标系，实现都必须输出 WGS84；
/// 接入高德定位时在实现内调用 [ChinaCoordinates.gcj02ToWgs84] 即可替换。
abstract class LocationEngine {
  Future<LocationAccess> checkAccess();

  /// 请求定位权限，仅可在界面可见时调用。
  Future<LocationAccess> requestAccess();

  /// 持续定位，取消订阅即停止。同一时间只允许一个订阅。
  /// 静止时也须按节奏输出，否则无法区分「没有移动」与「定位已失效」。
  Stream<LocationFix> watch(LocationRate rate);
}

/// 基于 geolocator 的实现。后台保活由原生陪伴看台负责，不启用插件自带的前台服务。
class GeolocatorLocationEngine implements LocationEngine {
  const GeolocatorLocationEngine();

  @override
  Future<LocationAccess> checkAccess() async =>
      _access(await Geolocator.checkPermission());

  @override
  Future<LocationAccess> requestAccess() async {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    return _access(permission);
  }

  Future<LocationAccess> _access(LocationPermission permission) async {
    switch (permission) {
      case LocationPermission.always:
      case LocationPermission.whileInUse:
        return await Geolocator.isLocationServiceEnabled()
            ? LocationAccess.granted
            : LocationAccess.serviceDisabled;
      case LocationPermission.deniedForever:
        return LocationAccess.deniedForever;
      case LocationPermission.denied:
      case LocationPermission.unableToDetermine:
        return LocationAccess.denied;
    }
  }

  @override
  Stream<LocationFix> watch(LocationRate rate) => Geolocator.getPositionStream(
        locationSettings: switch (rate) {
          LocationRate.normal => AndroidSettings(
              accuracy: LocationAccuracy.medium,
              distanceFilter: 0,
              intervalDuration: const Duration(minutes: 1),
            ),
          LocationRate.active => AndroidSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 0,
              intervalDuration: const Duration(seconds: 10),
            ),
        },
      ).map(
        (position) => LocationFix(
          point: LatLng(position.latitude, position.longitude),
          // Android 以 0 表示精度未知。
          accuracy: position.accuracy > 0 ? position.accuracy : null,
          timestamp: position.timestamp,
        ),
      );
}

/// WGS84 与 GCJ-02（国内地图使用的加偏坐标）互转。
abstract final class ChinaCoordinates {
  static const _a = 6378245.0;
  static const _ee = 0.00669342162296594323;

  /// 境外不加偏。此处采用业界通用的矩形近似，邻国边境附近会被一并视为境内。
  static bool isInChina(LatLng p) =>
      p.longitude >= 72.004 &&
      p.longitude <= 137.8347 &&
      p.latitude >= 0.8293 &&
      p.latitude <= 55.8271;

  static LatLng wgs84ToGcj02(LatLng wgs) {
    if (!isInChina(wgs)) return wgs;
    final x = wgs.longitude - 105.0;
    final y = wgs.latitude - 35.0;
    final radLat = wgs.latitude / 180.0 * math.pi;
    final sinLat = math.sin(radLat);
    final magic = 1 - _ee * sinLat * sinLat;
    final sqrtMagic = math.sqrt(magic);
    final dLat = _latOffset(x, y) *
        180.0 /
        ((_a * (1 - _ee)) / (magic * sqrtMagic) * math.pi);
    final dLng = _lngOffset(x, y) *
        180.0 /
        (_a / sqrtMagic * math.cos(radLat) * math.pi);
    return LatLng(wgs.latitude + dLat, wgs.longitude + dLng);
  }

  /// 官方没有逆变换，这里用迭代逼近，误差远小于 1 米。
  static LatLng gcj02ToWgs84(LatLng gcj) {
    if (!isInChina(gcj)) return gcj;
    var wgs = gcj;
    for (var i = 0; i < 5; i++) {
      final guess = wgs84ToGcj02(wgs);
      wgs = LatLng(
        wgs.latitude + gcj.latitude - guess.latitude,
        wgs.longitude + gcj.longitude - guess.longitude,
      );
    }
    return wgs;
  }

  static double _latOffset(double x, double y) =>
      -100.0 +
      2.0 * x +
      3.0 * y +
      0.2 * y * y +
      0.1 * x * y +
      0.2 * math.sqrt(x.abs()) +
      _wave(x) +
      (20.0 * math.sin(y * math.pi) + 40.0 * math.sin(y / 3.0 * math.pi)) *
          2.0 /
          3.0 +
      (160.0 * math.sin(y / 12.0 * math.pi) +
              320.0 * math.sin(y * math.pi / 30.0)) *
          2.0 /
          3.0;

  static double _lngOffset(double x, double y) =>
      300.0 +
      x +
      2.0 * y +
      0.1 * x * x +
      0.1 * x * y +
      0.1 * math.sqrt(x.abs()) +
      _wave(x) +
      (20.0 * math.sin(x * math.pi) + 40.0 * math.sin(x / 3.0 * math.pi)) *
          2.0 /
          3.0 +
      (150.0 * math.sin(x / 12.0 * math.pi) +
              300.0 * math.sin(x / 30.0 * math.pi)) *
          2.0 /
          3.0;

  static double _wave(double x) =>
      (20.0 * math.sin(6.0 * x * math.pi) +
          20.0 * math.sin(2.0 * x * math.pi)) *
      2.0 /
      3.0;
}

/// 地图底图。业务层坐标一律为 WGS84，绘制前用 [toMap] 换算，拾取后用 [fromMap] 还原。
enum MapTileSource {
  /// 高德栅格瓦片，GCJ-02 坐标系。
  amap(
    name: '高德地图',
    urlTemplate: 'https://webrd0{s}.is.autonavi.com/appmaptile'
        '?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}',
    subdomains: ['1', '2', '3', '4'],
    maxNativeZoom: 18,
    attribution: '© 高德地图',
    usesGcj02: true,
  ),

  /// OpenStreetMap，WGS84 坐标系，适合境外。
  osm(
    name: 'OpenStreetMap',
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    subdomains: [],
    maxNativeZoom: 19,
    attribution: '© OpenStreetMap contributors',
    usesGcj02: false,
  );

  const MapTileSource({
    required this.name,
    required this.urlTemplate,
    required this.subdomains,
    required this.maxNativeZoom,
    required this.attribution,
    required this.usesGcj02,
  });

  final String name;
  final String urlTemplate;
  final List<String> subdomains;
  final int maxNativeZoom;
  final String attribution;
  final bool usesGcj02;

  LatLng toMap(LatLng wgs) =>
      usesGcj02 ? ChinaCoordinates.wgs84ToGcj02(wgs) : wgs;

  LatLng fromMap(LatLng point) =>
      usesGcj02 ? ChinaCoordinates.gcj02ToWgs84(point) : point;
}

/// 两个 WGS84 坐标之间的球面距离（米）。
double distanceBetween(LatLng a, LatLng b) =>
    const Distance(roundResult: false, calculator: Haversine()).distance(a, b);

/// 距离文案。[uncertainty] 为双方精度之和，位置不够精确时不会误报「就在身边」。
String formatDistance(double meters, {double uncertainty = 0}) {
  if (meters <= math.max(uncertainty, 50)) {
    if (uncertainty <= 100) return '就在身边';
    if (uncertainty < 1000) return '${(uncertainty / 100).ceil() * 100} 米内';
    return '${(uncertainty / 1000).ceil()} 公里内';
  }
  if (meters < 995) return '${(meters / 10).round() * 10} 米';
  final km = meters / 1000;
  return '${km < 100 ? km.toStringAsFixed(1) : km.round()} 公里';
}

/// 返回 [fix] 所在的最近驻留点。精度明显差于驻留点半径时不作判断。
SemanticPlace? matchPlace(LocationFix fix, Iterable<SemanticPlace> places) {
  SemanticPlace? nearest;
  var nearestDistance = double.infinity;
  for (final place in places) {
    if ((fix.accuracy ?? 0) > place.radiusMeters * 2) continue;
    final distance = distanceBetween(fix.point, place.point);
    if (distance <= place.radiusMeters && distance < nearestDistance) {
      nearest = place;
      nearestDistance = distance;
    }
  }
  return nearest;
}
