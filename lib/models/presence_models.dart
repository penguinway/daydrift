import 'package:latlong2/latlong.dart';

/// 应用语义分类。[label] 会作为「模糊」粒度下的展示文案发给对方。
enum AppCategory {
  chat('聊天', '💬'),
  work('办公', '💼'),
  shortVideo('刷短视频', '🎵'),
  news('看资讯', '📰'),
  social('刷动态', '📢'),
  payment('支付', '💰'),
  shopping('购物', '🛒'),
  video('看视频', '📺'),
  music('听音乐', '🎵'),
  reading('阅读', '📖'),
  browsing('上网', '🌐'),
  game('玩游戏', '🎮'),
  map('看地图', '🗺️'),
  travel('出行', '🚗'),
  photo('拍照修图', '📷'),
  mail('处理邮件', '📧'),
  system('管理手机', '⚙️'),
  other('使用手机', '📱');

  const AppCategory(this.label, this.emoji);

  final String label;
  final String emoji;
}

/// 常见 App 的语义映射。
class AppSemantics {
  const AppSemantics._(this.category, [this._emoji]);

  final AppCategory category;
  final String? _emoji;

  String get emoji => _emoji ?? category.emoji;

  /// 未收录的应用按名称关键字推断。
  factory AppSemantics.of({String? packageName, String? appName}) =>
      _known[packageName] ?? AppSemantics._(_guess(appName ?? ''));

  static const _known = {
    'com.tencent.mm': AppSemantics._(AppCategory.chat), // 微信
    'com.tencent.mobileqq': AppSemantics._(AppCategory.chat, '🐧'), // QQ
    'com.tencent.wework': AppSemantics._(AppCategory.work), // 企业微信
    'com.alibaba.android.rimet': AppSemantics._(AppCategory.work), // 钉钉
    'com.ss.android.ugc.aweme': AppSemantics._(AppCategory.shortVideo), // 抖音
    'com.ss.android.article.news': AppSemantics._(AppCategory.news), // 今日头条
    'com.sina.weibo': AppSemantics._(AppCategory.social), // 微博
    'com.eg.android.AlipayGphone': AppSemantics._(AppCategory.payment), // 支付宝
    'com.taobao.taobao': AppSemantics._(AppCategory.shopping), // 淘宝
    'com.jingdong.app.mall': AppSemantics._(AppCategory.shopping), // 京东
    'com.xunmeng.pinduoduo': AppSemantics._(AppCategory.shopping), // 拼多多
    'tv.danmaku.bili': AppSemantics._(AppCategory.video), // 哔哩哔哩
    'com.netease.cloudmusic': AppSemantics._(AppCategory.music), // 网易云音乐
    'com.kugou.android': AppSemantics._(AppCategory.music), // 酷狗音乐
    'com.tencent.qqmusic': AppSemantics._(AppCategory.music), // QQ音乐
    'com.spotify.music': AppSemantics._(AppCategory.music), // Spotify
    'com.zhihu.android': AppSemantics._(AppCategory.reading), // 知乎
    'com.baidu.searchbox': AppSemantics._(AppCategory.browsing, '🔍'), // 百度
    'com.UCMobile': AppSemantics._(AppCategory.browsing), // UC浏览器
    'com.android.chrome': AppSemantics._(AppCategory.browsing), // Chrome
    'com.tencent.mtt': AppSemantics._(AppCategory.browsing), // QQ浏览器
    'com.google.android.youtube': AppSemantics._(AppCategory.video, '▶️'), // YouTube
    'com.smile.gifmaker': AppSemantics._(AppCategory.shortVideo, '📸'), // 快手
    'com.tencent.karaoke': AppSemantics._(AppCategory.music, '🎤'), // 全民K歌
    'com.tencent.tmgp.sgame': AppSemantics._(AppCategory.game), // 王者荣耀
    'com.tencent.ig': AppSemantics._(AppCategory.game), // 和平精英
    'com.miHoYo.Yuanshen': AppSemantics._(AppCategory.game), // 原神
    'com.autonavi.minimap': AppSemantics._(AppCategory.map), // 高德地图
    'com.baidu.BaiduMap': AppSemantics._(AppCategory.map), // 百度地图
    'com.didi.passenger': AppSemantics._(AppCategory.travel), // 滴滴
    'com.MobileTicket': AppSemantics._(AppCategory.travel, '🚄'), // 12306
    'com.mt.mtxx.mtxx': AppSemantics._(AppCategory.photo), // 美图秀秀
    'com.ss.android.ugc.trill': AppSemantics._(AppCategory.shortVideo), // TikTok
    'com.instagram.android': AppSemantics._(AppCategory.social, '📸'), // Instagram
    'com.whatsapp': AppSemantics._(AppCategory.chat), // WhatsApp
    'com.telegram.messenger': AppSemantics._(AppCategory.chat), // Telegram
    'com.twitter.android': AppSemantics._(AppCategory.social, '🐦'), // Twitter/X
    'com.facebook.katana': AppSemantics._(AppCategory.social, '👥'), // Facebook
    'com.google.android.gm': AppSemantics._(AppCategory.mail), // Gmail
    'com.microsoft.office.outlook': AppSemantics._(AppCategory.mail), // Outlook
    'com.android.vending': AppSemantics._(AppCategory.system, '🏪'), // Play Store
    'com.android.settings': AppSemantics._(AppCategory.system), // 设置
    'com.android.camera': AppSemantics._(AppCategory.photo), // 相机
    'com.android.gallery3d': AppSemantics._(AppCategory.photo, '🖼️'), // 相册
    'com.android.phone': AppSemantics._(AppCategory.chat, '📞'), // 电话
    'com.android.mms': AppSemantics._(AppCategory.chat), // 短信
  };

  static const _keywords = {
    AppCategory.music: ['music', '音乐'],
    AppCategory.game: ['game', '游戏'],
    AppCategory.video: ['video', '视频'],
    AppCategory.photo: ['camera', '相机'],
    AppCategory.map: ['map', '地图'],
    AppCategory.shopping: ['shop', '购物', 'mall'],
    AppCategory.browsing: ['browser', '浏览'],
    AppCategory.mail: ['mail', '邮件'],
    AppCategory.reading: ['read', '阅读', 'book'],
  };

  static AppCategory _guess(String appName) {
    // 对方使用「模糊」粒度时，收到的名称就是分类文案。
    for (final category in AppCategory.values) {
      if (category.label == appName) return category;
    }
    final name = appName.toLowerCase();
    for (final MapEntry(:key, :value) in _keywords.entries) {
      if (value.any(name.contains)) return key;
    }
    return AppCategory.other;
  }
}

/// 三段式隐私粒度，位置与应用各自独立设置。
enum PrivacyLevel {
  /// 精确坐标 / 具体应用。
  exact('精确'),

  /// 约 1 公里网格 / 仅应用分类。
  fuzzy('模糊'),

  /// 完全不分享。
  hidden('隐藏');

  const PrivacyLevel(this.label);

  final String label;

  /// 无法识别的值按最严格的粒度处理。
  static PrivacyLevel parse(Object? name) =>
      values.asNameMap()[name] ?? PrivacyLevel.hidden;
}

enum PlaceKind {
  home('家', '🏠'),
  company('公司', '🏢'),
  school('学校', '🏫'),
  other('常去的地方', '📍');

  const PlaceKind(this.label, this.emoji);

  final String label;
  final String emoji;
}

/// 语义驻留点，坐标为 WGS84。坐标只存本机，对方只能看到 [name]。
class SemanticPlace {
  const SemanticPlace({
    required this.id,
    required this.kind,
    required this.name,
    required this.point,
    this.radiusMeters = 150,
  });

  final String id;
  final PlaceKind kind;
  final String name;
  final LatLng point;
  final double radiusMeters;

  SemanticPlace copyWith({
    PlaceKind? kind,
    String? name,
    LatLng? point,
    double? radiusMeters,
  }) =>
      SemanticPlace(
        id: id,
        kind: kind ?? this.kind,
        name: name ?? this.name,
        point: point ?? this.point,
        radiusMeters: radiusMeters ?? this.radiusMeters,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'name': name,
        'latitude': point.latitude,
        'longitude': point.longitude,
        'radiusMeters': radiusMeters,
      };

  factory SemanticPlace.fromJson(Map<String, dynamic> json) => SemanticPlace(
        id: json['id'] as String,
        kind: PlaceKind.values.asNameMap()[json['kind']] ?? PlaceKind.other,
        name: json['name'] as String,
        point: LatLng(
          (json['latitude'] as num).toDouble(),
          (json['longitude'] as num).toDouble(),
        ),
        radiusMeters: (json['radiusMeters'] as num).toDouble(),
      );
}

/// 本机隐私设置。新用户默认「模糊」，更精确的分享由用户主动开启。
class PresenceSettings {
  const PresenceSettings({
    this.locationPrivacy = PrivacyLevel.fuzzy,
    this.appPrivacy = PrivacyLevel.fuzzy,
    this.blockedPackages = defaultBlockedPackages,
    this.places = const [],
  });

  /// 默认屏蔽支付与银行类应用。
  static const defaultBlockedPackages = {
    'com.eg.android.AlipayGphone', // 支付宝
    'com.unionpay', // 云闪付
    'com.icbc', // 工商银行
    'com.chinamworld.main', // 建设银行
    'com.android.bankabc', // 农业银行
    'com.chinamworld.bocmbci', // 中国银行
    'cmb.pb', // 招商银行
  };

  final PrivacyLevel locationPrivacy;
  final PrivacyLevel appPrivacy;

  /// 敏感应用黑名单，命中时对方只能看到 [PresenceSnapshot.maskedAppName]。
  final Set<String> blockedPackages;
  final List<SemanticPlace> places;

  PresenceSettings copyWith({
    PrivacyLevel? locationPrivacy,
    PrivacyLevel? appPrivacy,
    Set<String>? blockedPackages,
    List<SemanticPlace>? places,
  }) =>
      PresenceSettings(
        locationPrivacy: locationPrivacy ?? this.locationPrivacy,
        appPrivacy: appPrivacy ?? this.appPrivacy,
        blockedPackages: blockedPackages ?? this.blockedPackages,
        places: places ?? this.places,
      );

  Map<String, dynamic> toJson() => {
        'locationPrivacy': locationPrivacy.name,
        'appPrivacy': appPrivacy.name,
        'blockedPackages': blockedPackages.toList(),
        'places': places.map((e) => e.toJson()).toList(),
      };

  factory PresenceSettings.fromJson(Map<String, dynamic> json) =>
      PresenceSettings(
        locationPrivacy: PrivacyLevel.parse(json['locationPrivacy']),
        appPrivacy: PrivacyLevel.parse(json['appPrivacy']),
        blockedPackages:
            (json['blockedPackages'] as List<dynamic>).cast<String>().toSet(),
        places: (json['places'] as List<dynamic>)
            .map((e) => SemanticPlace.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// 设备凭证。令牌与签发它的服务器绑定，避免更换地址后把令牌发给别的服务器。
class PairCredentials {
  const PairCredentials({
    required this.serverUrl,
    required this.deviceId,
    required this.token,
    this.partnerId,
  });

  final String serverUrl;
  final String deviceId;
  final String token;
  final String? partnerId;

  PairCredentials withPartner(String? partnerId) => PairCredentials(
        serverUrl: serverUrl,
        deviceId: deviceId,
        token: token,
        partnerId: partnerId,
      );

  Map<String, dynamic> toJson() => {
        'serverUrl': serverUrl,
        'deviceId': deviceId,
        'token': token,
        'partnerId': partnerId,
      };

  factory PairCredentials.fromJson(Map<String, dynamic> json) =>
      PairCredentials(
        serverUrl: json['serverUrl'] as String,
        deviceId: json['deviceId'] as String,
        token: json['token'] as String,
        partnerId: json['partnerId'] as String?,
      );

  // 不输出令牌，避免进入日志。
  @override
  String toString() => 'PairCredentials($deviceId, partner: $partnerId)';
}

/// 6 位配对邀请码。
class PairInvite {
  const PairInvite({required this.code, required this.expiresAt});

  final String code;
  final DateTime expiresAt;
}

/// 一次定位结果，坐标为 WGS84。
class LocationFix {
  const LocationFix({
    required this.point,
    required this.timestamp,
    this.accuracy,
  });

  final LatLng point;
  final double? accuracy;
  final DateTime timestamp;
}

enum ScreenState { on, locked, off }

/// 原生采集的本机微状态，字段对应 presence 通道的 getDevicePresence。
class DevicePresence {
  const DevicePresence({
    this.screen,
    this.packageName,
    this.appName,
    this.appSince,
    this.battery,
    this.charging,
    this.silent,
    this.headphones,
    this.usagePermission = false,
    this.sampledAt,
  });

  final ScreenState? screen;
  final String? packageName;
  final String? appName;
  final DateTime? appSince;
  final int? battery;
  final bool? charging;
  final bool? silent;
  final bool? headphones;
  final bool usagePermission;

  /// 采集时刻，用于判断本机状态是否已过期。
  final DateTime? sampledAt;

  factory DevicePresence.fromMap(Map<Object?, Object?> map) {
    final app = map['foregroundApp'] as Map<Object?, Object?>?;
    final battery = map['battery'] as Map<Object?, Object?>?;
    final audio = map['audio'] as Map<Object?, Object?>?;
    final since = app?['since'] as int?;
    final sampled = map['timestamp'] as int?;
    final ringer = audio?['ringerMode'];
    final headphones = audio?['headphones'];
    return DevicePresence(
      screen: ScreenState.values.asNameMap()[map['screenState']],
      packageName: app?['packageName'] as String?,
      appName: app?['appName'] as String?,
      appSince:
          since == null ? null : DateTime.fromMillisecondsSinceEpoch(since),
      battery: battery?['level'] as int?,
      charging: battery?['charging'] as bool?,
      silent: ringer == null ? null : ringer == 'silent',
      headphones: headphones == null ? null : headphones != 'none',
      usagePermission: map['usagePermission'] == true,
      sampledAt:
          sampled == null ? null : DateTime.fromMillisecondsSinceEpoch(sampled),
    );
  }
}

enum TripStatus { active, arrived, cancelled }

/// 行程相对于查看者的阶段，由 [tripPhase] 推导，不会上报。
enum TripPhase {
  ongoing('进行中'),
  overdue('超时未到'),
  lost('失去联系'),
  arrived('已到达'),
  cancelled('已取消');

  const TripPhase(this.label);

  final String label;
}

/// 「回家护航」行程中可以发给对方的部分，不含任何坐标。
class Trip {
  const Trip({
    required this.id,
    required this.status,
    required this.destination,
    required this.startedAt,
    required this.etaAt,
    this.remainingMeters,
    this.endedAt,
  });

  final String id;
  final TripStatus status;
  final String destination;
  final DateTime startedAt;
  final DateTime etaAt;

  /// 取整到 100 米的剩余距离；没有可用定位时为 null。
  final int? remainingMeters;
  final DateTime? endedAt;

  bool get isActive => status == TripStatus.active;

  Trip withRemaining(int? meters) => Trip(
        id: id,
        status: status,
        destination: destination,
        startedAt: startedAt,
        etaAt: etaAt,
        remainingMeters: meters,
        endedAt: endedAt,
      );

  Trip ended(TripStatus status, DateTime at) => Trip(
        id: id,
        status: status,
        destination: destination,
        startedAt: startedAt,
        etaAt: etaAt,
        remainingMeters: status == TripStatus.arrived ? 0 : null,
        endedAt: at,
      );

  /// 服务端要求七个字段全部出现，可空字段也须显式传 null。
  Map<String, dynamic> toWire() => {
        'id': id,
        'status': status.name,
        'destination': destination,
        'startedAt': _utc(startedAt),
        'etaAt': _utc(etaAt),
        'remainingMeters': remainingMeters,
        'endedAt': endedAt == null ? null : _utc(endedAt!),
      };

  factory Trip.fromWire(Map<String, dynamic> json) {
    final endedAt = json['endedAt'] as String?;
    return Trip(
      id: json['id'] as String,
      status: TripStatus.values.byName(json['status'] as String),
      destination: json['destination'] as String,
      startedAt: DateTime.parse(json['startedAt'] as String),
      etaAt: DateTime.parse(json['etaAt'] as String),
      remainingMeters: json['remainingMeters'] as int?,
      endedAt: endedAt == null ? null : DateTime.parse(endedAt),
    );
  }

  static String _utc(DateTime time) => DateTime.fromMillisecondsSinceEpoch(
        time.millisecondsSinceEpoch,
        isUtc: true,
      ).toIso8601String();

  Object get _content => (
        id,
        status,
        destination,
        startedAt.millisecondsSinceEpoch,
        etaAt.millisecondsSinceEpoch,
        remainingMeters,
        endedAt?.millisecondsSinceEpoch,
      );

  @override
  bool operator ==(Object other) => other is Trip && _content == other._content;

  @override
  int get hashCode => _content.hashCode;
}

/// 本机保存的行程。[place] 含目的地坐标，只存本机。
class TripRecord {
  const TripRecord({required this.trip, required this.place});

  final Trip trip;
  final SemanticPlace place;

  TripRecord withTrip(Trip trip) => TripRecord(trip: trip, place: place);

  Map<String, dynamic> toJson() =>
      {'trip': trip.toWire(), 'place': place.toJson()};

  factory TripRecord.fromJson(Map<String, dynamic> json) => TripRecord(
        trip: Trip.fromWire(json['trip'] as Map<String, dynamic>),
        place: SemanticPlace.fromJson(json['place'] as Map<String, dynamic>),
      );
}

/// 见面提示的持久化状态，避免重启后重复提示。
class EncounterMemory {
  const EncounterMemory({this.promptedAt, this.departed = true, this.pending});

  /// 上次提示的时间，用于冷却。
  final DateTime? promptedAt;

  /// 上次提示之后双方是否已经明确分开。
  final bool departed;

  /// 等待用户确认的见面时间。
  final DateTime? pending;

  EncounterMemory withoutPending() =>
      EncounterMemory(promptedAt: promptedAt, departed: departed);

  Map<String, dynamic> toJson() => {
        'promptedAt': promptedAt?.millisecondsSinceEpoch,
        'departed': departed,
        'pending': pending?.millisecondsSinceEpoch,
      };

  factory EncounterMemory.fromJson(Map<String, dynamic> json) {
    DateTime? time(String key) {
      final ms = json[key] as int?;
      return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
    }

    return EncounterMemory(
      promptedAt: time('promptedAt'),
      departed: json['departed'] as bool,
      pending: time('pending'),
    );
  }
}

/// 已为对方某次行程发过的通知，按行程 id 去重。
class TripAlertMemory {
  const TripAlertMemory({this.tripId, this.sent = const {}});

  final String? tripId;
  final Set<String> sent;

  Map<String, dynamic> toJson() => {'tripId': tripId, 'sent': sent.toList()};

  factory TripAlertMemory.fromJson(Map<String, dynamic> json) =>
      TripAlertMemory(
        tripId: json['tripId'] as String?,
        sent: (json['sent'] as List<dynamic>).cast<String>().toSet(),
      );
}

/// 双方之间传输的状态快照，字段与服务端 presence_update 对应。
class PresenceSnapshot {
  const PresenceSnapshot({
    this.point,
    this.accuracy,
    this.place,
    this.packageName,
    this.appName,
    this.appSince,
    this.screenOn,
    this.locked,
    this.battery,
    this.charging,
    this.silent,
    this.headphones,
    this.paused = false,
    this.trip,
    this.updatedAt,
  });

  /// 暂停分享，同时清空服务端保存的旧内容。
  static const pausedSnapshot = PresenceSnapshot(paused: true);

  /// 黑名单应用脱敏后的名称。
  static const maskedAppName = '私密应用';

  /// 模糊位置的网格边长，约 1 公里。
  static const _fuzzyGridDegrees = 0.01;
  static const _fuzzyAccuracyMeters = 1000.0;

  /// 上报心跳为 5 分钟，超过此时长未更新就不再继续累加停留时长。
  static const _maxExtrapolation = Duration(minutes: 6);

  /// WGS84 坐标。
  final LatLng? point;
  final double? accuracy;
  final String? place;
  final String? packageName;
  final String? appName;

  /// 本次连续使用的起点。以起点而非时长保存，内容不变时便于去重。
  final DateTime? appSince;
  final bool? screenOn;
  final bool? locked;
  final int? battery;
  final bool? charging;
  final bool? silent;
  final bool? headphones;
  final bool paused;

  /// 回家护航行程，暂停时不携带。
  final Trip? trip;

  /// 服务端收到快照的时间，仅对方的快照有值。
  final DateTime? updatedAt;

  /// 按隐私设置生成可发给对方的快照，所有脱敏都在离开本机前完成。
  factory PresenceSnapshot.compose({
    required PresenceSettings settings,
    DevicePresence? device,
    LocationFix? fix,
    SemanticPlace? place,
    Trip? trip,
  }) {
    LatLng? point;
    double? accuracy;
    if (fix != null && settings.locationPrivacy != PrivacyLevel.hidden) {
      final raw = fix.accuracy;
      accuracy = raw != null && raw.isFinite && raw >= 0 ? raw : null;
      point = fix.point;
      if (settings.locationPrivacy == PrivacyLevel.fuzzy) {
        point = LatLng(_toGrid(point.latitude), _toGrid(point.longitude));
        if (accuracy == null || accuracy < _fuzzyAccuracyMeters) {
          accuracy = _fuzzyAccuracyMeters;
        }
      }
    }

    String? packageName;
    String? appName;
    DateTime? appSince;
    final currentPackage = device?.packageName;
    if (currentPackage != null && settings.appPrivacy != PrivacyLevel.hidden) {
      if (settings.blockedPackages.contains(currentPackage)) {
        appName = maskedAppName;
      } else {
        appSince = device!.appSince;
        if (settings.appPrivacy == PrivacyLevel.exact) {
          packageName = currentPackage;
          appName = device.appName;
        } else {
          appName = AppSemantics.of(
            packageName: currentPackage,
            appName: device.appName,
          ).category.label;
        }
      }
    }

    final screen = device?.screen;
    return PresenceSnapshot(
      point: point,
      accuracy: accuracy,
      place: point == null ? null : place?.name,
      packageName: packageName,
      appName: appName,
      appSince: appSince,
      screenOn: screen == null ? null : screen != ScreenState.off,
      // 息屏时系统未必已经上锁，不做判断。
      locked: switch (screen) {
        ScreenState.on => false,
        ScreenState.locked => true,
        _ => null,
      },
      battery: device?.battery,
      charging: device?.charging,
      silent: device?.silent,
      headphones: device?.headphones,
      trip: trip,
    );
  }

  /// 供不支持行程的旧服务端使用。
  PresenceSnapshot withoutTrip() => trip == null
      ? this
      : PresenceSnapshot(
          point: point,
          accuracy: accuracy,
          place: place,
          packageName: packageName,
          appName: appName,
          appSince: appSince,
          screenOn: screenOn,
          locked: locked,
          battery: battery,
          charging: charging,
          silent: silent,
          headphones: headphones,
          paused: paused,
          updatedAt: updatedAt,
        );

  static double _toGrid(double degrees) => double.parse(
        ((degrees / _fuzzyGridDegrees).round() * _fuzzyGridDegrees)
            .toStringAsFixed(2),
      );

  AppSemantics? get appSemantics => packageName == null && appName == null
      ? null
      : appName == maskedAppName
          ? const AppSemantics._(AppCategory.other, '🔒')
          : AppSemantics.of(packageName: packageName, appName: appName);

  /// 当前应用的连续使用时长。对方失联后停止累加。
  Duration? appDuration(DateTime now) {
    final since = appSince;
    if (since == null) return null;
    final limit = updatedAt?.add(_maxExtrapolation);
    final end = limit != null && now.isAfter(limit) ? limit : now;
    final duration = end.difference(since);
    return duration.isNegative ? Duration.zero : duration;
  }

  /// 一句话摘要，用于通知栏看台。
  String get summary {
    if (paused) return 'TA 暂停了分享';
    final parts = [
      ?place,
      if (screenOn == false)
        '手机已息屏'
      else if (locked == true)
        '手机已锁屏'
      else if (appName != null)
        '${appSemantics!.emoji} $appName',
      if (battery != null) '电量 $battery%${charging == true ? ' 充电中' : ''}',
    ];
    return parts.isEmpty ? 'TA 在线' : parts.join(' · ');
  }

  /// 服务端上报格式。[now] 用于换算停留时长，不含 updatedAt。
  Map<String, dynamic> toWire(DateTime now) {
    if (paused) return {'paused': true};
    return {
      'latitude': ?point?.latitude,
      'longitude': ?point?.longitude,
      if (point != null) 'accuracy': ?accuracy,
      'place': ?_text(place, 80),
      'packageName': ?_text(packageName, 255),
      'appName': ?_text(appName, 100),
      'durationSeconds': ?appDuration(now)?.inSeconds,
      'screenOn': ?screenOn,
      'locked': ?locked,
      'battery': ?battery,
      'charging': ?charging,
      'silent': ?silent,
      'headphones': ?headphones,
      'paused': false,
      // 旧服务端连值为 null 的 trip 也会拒收，无行程时必须省略。
      'trip': ?trip?.toWire(),
    };
  }

  /// 解析对方快照；字段类型不符时抛出 [TypeError] 或 [FormatException]。
  factory PresenceSnapshot.fromWire(Map<String, dynamic> json) {
    final latitude = (json['latitude'] as num?)?.toDouble();
    final longitude = (json['longitude'] as num?)?.toDouble();
    final duration = json['durationSeconds'] as int?;
    final updatedAt = DateTime.parse(json['updatedAt'] as String);
    final paused = json['paused'] as bool? ?? false;
    return PresenceSnapshot(
      point: latitude == null || longitude == null
          ? null
          : LatLng(latitude, longitude),
      accuracy: (json['accuracy'] as num?)?.toDouble(),
      place: json['place'] as String?,
      packageName: json['packageName'] as String?,
      appName: json['appName'] as String?,
      appSince: duration == null
          ? null
          : updatedAt.subtract(Duration(seconds: duration)),
      screenOn: json['screenOn'] as bool?,
      locked: json['locked'] as bool?,
      battery: json['battery'] as int?,
      charging: json['charging'] as bool?,
      silent: json['silent'] as bool?,
      headphones: json['headphones'] as bool?,
      paused: paused,
      trip: paused ? null : _parseTrip(json['trip']),
      updatedAt: updatedAt,
    );
  }

  /// 行程无法识别时忽略，不影响快照的其他内容。
  static Trip? _parseTrip(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    try {
      return Trip.fromWire(json);
    } on Object {
      return null;
    }
  }

  /// 除 [updatedAt] 外内容是否一致，用于上报去重。
  bool sameContent(PresenceSnapshot? other) =>
      other != null && _content == other._content;

  Object get _content => (
        point,
        accuracy,
        place,
        packageName,
        appName,
        appSince,
        screenOn,
        locked,
        battery,
        charging,
        silent,
        headphones,
        paused,
        trip,
      );

  static String? _text(String? value, int maxLength) {
    if (value == null) return null;
    final clean = cleanWireText(value, maxLength);
    return clean.isEmpty ? null : clean;
  }
}

/// 去除控制字符并按 UTF-16 码元截断，不会截断半个表情。
String cleanWireText(String value, int maxLength) {
  final clean = value.replaceAll(RegExp(r'[\u0000-\u001f]+'), ' ').trim();
  if (clean.length <= maxLength) return clean;
  var end = maxLength;
  if ((clean.codeUnitAt(end - 1) & 0xFC00) == 0xD800) end--;
  return clean.substring(0, end);
}

/// 对方主动发来的心情气泡。
class PartnerMood {
  const PartnerMood({required this.text, required this.receivedAt});

  final String text;
  final DateTime receivedAt;
}

enum NudgeKind { heartbeat, poke }

enum PauseDuration {
  oneHour('1 小时', Duration(hours: 1)),
  threeHours('3 小时', Duration(hours: 3));

  const PauseDuration(this.label, this.value);

  final String label;
  final Duration value;
}

enum SyncConnection { offline, connecting, online }

enum LocationAccess { unknown, granted, denied, deniedForever, serviceDisabled }

/// 「此刻」与「我们」页面使用的完整状态。
class PresenceState {
  const PresenceState({
    this.settings = const PresenceSettings(),
    this.serverUrl,
    this.partnerId,
    this.invite,
    this.connection = SyncConnection.offline,
    this.partner,
    this.partnerMood,
    this.partnerViewing = false,
    this.myMood,
    this.device,
    this.myFix,
    this.myPlace,
    this.distanceMeters,
    this.pausedUntil,
    this.locationAccess = LocationAccess.unknown,
    this.companionRunning = false,
    this.inSync = false,
    this.encounter,
    this.trip,
    this.tripPhase,
    this.tripError,
    this.partnerTripPhase,
  });

  final PresenceSettings settings;
  final String? serverUrl;
  final String? partnerId;

  /// 尚未被使用的邀请码，配对成功后清空。
  final PairInvite? invite;
  final SyncConnection connection;
  final PresenceSnapshot? partner;
  final PartnerMood? partnerMood;

  /// 对方正在查看我。
  final bool partnerViewing;
  final String? myMood;
  final DevicePresence? device;
  final LocationFix? myFix;
  final SemanticPlace? myPlace;

  /// 双方实时距离，任一方没有位置时为 null。
  final double? distanceMeters;
  final DateTime? pausedUntil;
  final LocationAccess locationAccess;
  final bool companionRunning;

  /// 默契同频：双方此刻正亮屏使用同一个应用。
  final bool inSync;

  /// 等待用户确认的见面，值为见面开始的时间。确认前不做任何记录。
  final DateTime? encounter;

  /// 我的行程，结束后保留一段时间供离线的对方查看。
  final Trip? trip;
  final TripPhase? tripPhase;

  /// 行程无法共享的原因，可直接展示。
  final String? tripError;

  /// 对方行程的阶段，行程内容见 [partner]；没有行程时为 null。
  final TripPhase? partnerTripPhase;

  bool get isPaired => partnerId != null;
  bool get isPaused => pausedUntil != null;

  /// 可空字段以函数传入，从而能够显式置空。
  PresenceState copyWith({
    PresenceSettings? settings,
    String? Function()? serverUrl,
    String? Function()? partnerId,
    PairInvite? Function()? invite,
    SyncConnection? connection,
    PresenceSnapshot? Function()? partner,
    PartnerMood? Function()? partnerMood,
    bool? partnerViewing,
    String? Function()? myMood,
    DevicePresence? Function()? device,
    LocationFix? Function()? myFix,
    SemanticPlace? Function()? myPlace,
    double? Function()? distanceMeters,
    DateTime? Function()? pausedUntil,
    LocationAccess? locationAccess,
    bool? companionRunning,
    bool? inSync,
    DateTime? Function()? encounter,
    Trip? Function()? trip,
    TripPhase? Function()? tripPhase,
    String? Function()? tripError,
    TripPhase? Function()? partnerTripPhase,
  }) =>
      PresenceState(
        settings: settings ?? this.settings,
        serverUrl: serverUrl == null ? this.serverUrl : serverUrl(),
        partnerId: partnerId == null ? this.partnerId : partnerId(),
        invite: invite == null ? this.invite : invite(),
        connection: connection ?? this.connection,
        partner: partner == null ? this.partner : partner(),
        partnerMood: partnerMood == null ? this.partnerMood : partnerMood(),
        partnerViewing: partnerViewing ?? this.partnerViewing,
        myMood: myMood == null ? this.myMood : myMood(),
        device: device == null ? this.device : device(),
        myFix: myFix == null ? this.myFix : myFix(),
        myPlace: myPlace == null ? this.myPlace : myPlace(),
        distanceMeters:
            distanceMeters == null ? this.distanceMeters : distanceMeters(),
        pausedUntil: pausedUntil == null ? this.pausedUntil : pausedUntil(),
        locationAccess: locationAccess ?? this.locationAccess,
        companionRunning: companionRunning ?? this.companionRunning,
        inSync: inSync ?? this.inSync,
        encounter: encounter == null ? this.encounter : encounter(),
        trip: trip == null ? this.trip : trip(),
        tripPhase: tripPhase == null ? this.tripPhase : tripPhase(),
        tripError: tripError == null ? this.tripError : tripError(),
        partnerTripPhase: partnerTripPhase == null
            ? this.partnerTripPhase
            : partnerTripPhase(),
      );
}
