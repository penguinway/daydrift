import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/presence_models.dart';
import '../providers/presence_provider.dart';
import '../services/location_engine.dart';

/// 心跳为「咚—哒」两段，戳一下为短促一下。
Future<void> playNudgeHaptic(NudgeKind kind) async {
  switch (kind) {
    case NudgeKind.heartbeat:
      await HapticFeedback.mediumImpact();
      await Future<void>.delayed(const Duration(milliseconds: 160));
      await HapticFeedback.heavyImpact();
    case NudgeKind.poke:
      await HapticFeedback.lightImpact();
  }
}

/// 瓦片加载方式，测试中可替换为不联网的实现。
final mapTileProviderFactory = Provider<TileProvider Function()>(
    (_) => () => NetworkTileProvider(silenceExceptions: true));

/// 「此刻」：全屏柔光地图，叠加距离岛、双人气泡与状态抽屉。
class NowScreen extends ConsumerStatefulWidget {
  const NowScreen({super.key, required this.onOpenPairing});

  final VoidCallback onOpenPairing;

  @override
  ConsumerState<NowScreen> createState() => _NowScreenState();
}

class _NowScreenState extends ConsumerState<NowScreen> {
  static const _markerSize = Size(168, 156);

  final _map = MapController();
  bool _mapReady = false;

  /// 随 TileLayer 一同创建和释放，重建界面时必须复用，否则会泄漏网络连接。
  late TileProvider _tiles = ref.read(mapTileProviderFactory)();

  /// 用户拖动地图后不再自动移动镜头，直到点「回到我们」。
  bool _follow = true;
  bool _fitted = false;
  bool _expanded = false;

  int _partnerPulse = 0;
  int _myPulse = 0;
  DateTime _now = DateTime.now();
  late final Timer _clock;

  @override
  void initState() {
    super.initState();
    // 刷新「几分钟前」与停留时长。
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clock.cancel();
    _map.dispose();
    super.dispose();
  }

  List<LatLng> _points(PresenceState? s) {
    final source = ref.read(mapTileSourceProvider);
    return [
      if (s?.partner?.point case final point?) source.toMap(point),
      if (s?.myFix case final fix?) source.toMap(fix.point),
    ];
  }

  /// 让双方都落在距离岛与抽屉之间。[force] 为 false 时仅在有人移出画面后调整。
  void _fitCamera({bool force = false}) {
    if (!_mapReady || !mounted) return;
    final points = _points(ref.read(presenceProvider).valueOrNull);
    if (points.isEmpty) return;
    final camera = _map.camera;
    if (!force && _fitted && points.every(camera.visibleBounds.contains)) return;

    final size = camera.nonRotatedSize;
    final insets = MediaQuery.paddingOf(context);
    var top = insets.top + 100 + _markerSize.height;
    var bottom = insets.bottom + 190 + _markerSize.height;
    final scale = math.min(1.0, size.height * 0.8 / (top + bottom));
    top *= scale;
    bottom *= scale;
    final side = math.min(60.0, size.width * 0.2);
    _map.fitCamera(CameraFit.coordinates(
      coordinates: points,
      padding: EdgeInsets.fromLTRB(side, top, side, bottom),
      maxZoom: 15,
    ));
    _fitted = true;
  }

  void _recenter() {
    _follow = true;
    if (_points(ref.read(presenceProvider).valueOrNull).isEmpty) {
      showIslandToast(ScaffoldMessenger.of(context), '还没有可以显示的位置');
      return;
    }
    _fitCamera(force: true);
  }

  void _sendNudge(NudgeKind kind) {
    try {
      ref.read(presenceProvider.notifier).sendNudge(kind);
    } catch (e) {
      showIslandToast(ScaffoldMessenger.of(context), describeError(e));
      return;
    }
    unawaited(playNudgeHaptic(kind));
    setState(() => _partnerPulse++);
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(presenceProvider);
    final s = async.valueOrNull;

    ref.listen(presenceProvider, (_, next) {
      final value = next.valueOrNull;
      if (value == null) return;
      // 解绑或暂停后双方位置都消失，下次出现时重新取景。
      if (_points(value).isEmpty) {
        _fitted = false;
      } else if (_follow) {
        _fitCamera();
      }
    });
    ref.listen(nudgeProvider, (_, next) {
      if (next.hasValue) setState(() => _myPulse++);
    });
    ref.listen(mapTileSourceProvider, (_, _) {
      _tiles = ref.read(mapTileProviderFactory)();
      // 坐标系随底图变化，待标记按新坐标重建后再取景。
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _fitCamera(force: true));
    });

    final insets = MediaQuery.paddingOf(context);
    final floating = [
      if (s != null && s.isPaired && s.partner?.point == null)
        _partnerBubble(s, _BubbleStand.none),
      if (s != null && s.isPaired && s.myFix == null)
        _myBubble(s, _BubbleStand.none),
    ];

    return LayoutBuilder(
      builder: (context, constraints) => Stack(
        fit: StackFit.expand,
        children: [
          _buildMap(s),
          Positioned(
            top: insets.top + 12,
            left: 16,
            right: 16,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _DistanceIsland(state: s, now: _now),
                if (floating.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        for (final bubble in floating)
                          Flexible(
                            child: ConstrainedBox(
                              constraints:
                                  BoxConstraints(maxWidth: _markerSize.width),
                              child: bubble,
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          Positioned(
            left: 12,
            right: 12,
            bottom: insets.bottom + 4,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!_expanded)
                  _MapTools(
                    onRecenter: _recenter,
                    source: ref.watch(mapTileSourceProvider),
                    onSwitchSource: () => ref
                            .read(mapTileSourceProvider.notifier)
                            .state =
                        ref.read(mapTileSourceProvider) == MapTileSource.amap
                            ? MapTileSource.osm
                            : MapTileSource.amap,
                  ),
                ConstrainedBox(
                  constraints: BoxConstraints(
                      maxHeight: constraints.maxHeight * 0.56),
                  child: async.hasError && s == null
                      ? IslandCard(
                          frosted: true,
                          child: _DrawerNotice(
                            title: '没能读取陪伴状态',
                            message: describeError(async.error!),
                            action: '重试',
                            onAction: () => ref.invalidate(presenceProvider),
                          ),
                        )
                      : _buildDrawer(s),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // === 地图 ===

  Widget _buildMap(PresenceState? s) {
    final t = SoftIsland.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final source = ref.watch(mapTileSourceProvider);
    final partnerPoint = s?.partner?.point;
    final fix = s?.myFix;
    // 偏北的一方气泡在上，另一方在下，两人再近也不会互相遮挡。
    final partnerAbove = partnerPoint == null ||
        fix == null ||
        partnerPoint.latitude >= fix.point.latitude;

    return FlutterMap(
      mapController: _map,
      options: MapOptions(
        initialCenter: const LatLng(34.5, 108.5),
        initialZoom: 4,
        minZoom: 3,
        maxZoom: 19,
        backgroundColor: t.canvas,
        backgroundGridOptions: PlaceholderGridOptions(
            color: t.hairline, majorStrokeWidth: 1, numOfMinors: 0),
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
        onMapReady: () {
          _mapReady = true;
          WidgetsBinding.instance.addPostFrameCallback((_) => _fitCamera());
        },
        onPositionChanged: (_, hasGesture) {
          if (hasGesture) _follow = false;
        },
      ),
      children: [
        ColorFiltered(
          colorFilter: dark ? _moonlight : _mist,
          child: TileLayer(
            // 换底图时重建，避免残留旧坐标系的瓦片。
            key: ValueKey(source),
            urlTemplate: source.urlTemplate,
            subdomains: source.subdomains,
            maxNativeZoom: source.maxNativeZoom,
            userAgentPackageName: 'com.ufomiao.love_time',
            tileProvider: _tiles,
          ),
        ),
        CircleLayer(
          circles: [
            if (partnerPoint != null)
              _accuracyCircle(
                  source.toMap(partnerPoint), s!.partner!.accuracy, t.berry),
            if (fix != null)
              _accuracyCircle(source.toMap(fix.point), fix.accuracy, t.jade),
          ],
        ),
        MarkerLayer(
          markers: [
            if (fix != null)
              _marker(source.toMap(fix.point), above: !partnerAbove,
                  build: (stand) => _myBubble(s!, stand)),
            if (partnerPoint != null)
              _marker(source.toMap(partnerPoint), above: partnerAbove,
                  build: (stand) => _partnerBubble(s!, stand)),
          ],
        ),
      ],
    );
  }

  CircleMarker _accuracyCircle(LatLng point, double? accuracy, Color color) =>
      CircleMarker(
        point: point,
        radius: accuracy ?? 0,
        useRadiusInMeter: true,
        color: color.withValues(alpha: 0.10),
        borderColor: color.withValues(alpha: 0.28),
        borderStrokeWidth: 1,
      );

  Marker _marker(
    LatLng point, {
    required bool above,
    required Widget Function(_BubbleStand stand) build,
  }) =>
      Marker(
        point: point,
        width: _markerSize.width,
        height: _markerSize.height,
        alignment: above ? Alignment.topCenter : Alignment.bottomCenter,
        child: Align(
          alignment: above ? Alignment.bottomCenter : Alignment.topCenter,
          child: build(above ? _BubbleStand.above : _BubbleStand.below),
        ),
      );

  /// 保留少许饱和度后整体提亮，呈现晨雾感。
  static final _mist = _softFilter(
      saturation: 0.55, gain: 0.82, offset: const [40, 42, 46]);

  /// 反转亮度并保持色相，呈现月光海面。
  static final _moonlight = _softFilter(
      saturation: -0.5, gain: -0.72, offset: const [200, 205, 217]);

  static ColorFilter _softFilter({
    required double saturation,
    required double gain,
    required List<double> offset,
  }) {
    const luminance = [0.213, 0.715, 0.072];
    return ColorFilter.matrix([
      for (var row = 0; row < 3; row++) ...[
        for (var col = 0; col < 3; col++)
          gain *
              (luminance[col] * (1 - saturation) + (row == col ? saturation : 0)),
        0,
        offset[row],
      ],
      0, 0, 0, 1, 0, //
    ]);
  }

  // === 气泡 ===

  Widget _partnerBubble(PresenceState s, _BubbleStand stand) {
    final t = SoftIsland.of(context);
    return _PersonBubble(
      key: const ValueKey('bubble-partner'),
      name: 'TA',
      color: t.berry,
      onColor: t.onBerry,
      badge: _badge(s.partner),
      mood: s.partnerMood?.text,
      stand: stand,
      pulse: _partnerPulse,
    );
  }

  Widget _myBubble(PresenceState s, _BubbleStand stand) {
    final t = SoftIsland.of(context);
    return _PersonBubble(
      key: const ValueKey('bubble-me'),
      name: '我',
      color: t.jade,
      onColor: t.islandSolid,
      badge: _badge(sharedSnapshot(s)),
      mood: s.myMood,
      stand: stand,
      pulse: _myPulse,
    );
  }

  static String? _badge(PresenceSnapshot? snapshot) {
    if (snapshot == null) return null;
    if (snapshot.paused) return '⏸️';
    if (snapshot.screenOn == false) return '🌙';
    if (snapshot.locked == true) return '🔒';
    return snapshot.appSemantics?.emoji;
  }

  // === 抽屉 ===

  Widget _buildDrawer(PresenceState? s) {
    if (s == null) {
      return const IslandCard(
        frosted: true,
        child: Center(heightFactor: 1, child: CircularProgressIndicator()),
      );
    }
    if (!s.isPaired) {
      return IslandCard(
        frosted: true,
        child: _DrawerNotice(
          title: '还没有和 TA 连在一起',
          message: '交换 6 位配对码后，就能在这里看到彼此的此刻。',
          action: '去配对',
          onAction: widget.onOpenPairing,
        ),
      );
    }
    return _PresenceDrawer(
      state: s,
      now: _now,
      expanded: _expanded,
      onExpandedChanged: (value) => setState(() => _expanded = value),
      onNudge: _sendNudge,
    );
  }
}

/// 对方实际能看到的我，已按隐私设置脱敏。
PresenceSnapshot sharedSnapshot(PresenceState s) => s.isPaused
    ? PresenceSnapshot.pausedSnapshot
    : PresenceSnapshot.compose(
        settings: s.settings,
        device: s.device,
        fix: s.myFix,
        place: s.myPlace,
      );

String _formatAgo(DateTime time, DateTime now) {
  final gap = now.difference(time);
  if (gap.inMinutes < 1) return '刚刚更新';
  if (gap.inHours < 1) return '${gap.inMinutes} 分钟前更新';
  if (gap.inDays < 1) return '${gap.inHours} 小时前更新';
  return '${gap.inDays} 天前更新';
}

// === 距离岛 ===

class _DistanceIsland extends StatelessWidget {
  const _DistanceIsland({required this.state, required this.now});

  final PresenceState? state;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final s = state;
    final paired = s != null && s.isPaired;
    final meters = s?.distanceMeters;
    final (skyIcon, sky) = _sky(now.hour);

    return IslandCard(
      frosted: true,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(paired ? '我们相距' : '此刻',
                    style: TextStyle(fontSize: 12, color: t.inkSoft)),
                const SizedBox(height: 2),
                Text(
                  !paired
                      ? '时光 · DayDrift'
                      : meters == null
                          ? _unknownReason(s)
                          : formatDistance(
                              meters,
                              uncertainty: (s.myFix?.accuracy ?? 0) +
                                  (s.partner?.accuracy ?? 0),
                            ),
                  key: const ValueKey('distance'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: numeralStyle(
                    size: meters == null ? 17 : 26,
                    color: t.ink,
                    weight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(skyIcon, size: 16, color: t.berry),
                  const SizedBox(width: 4),
                  Text(sky, style: TextStyle(fontSize: 13, color: t.ink)),
                ],
              ),
              if (paired) ...[
                const SizedBox(height: 6),
                _ConnectionLine(state: s),
              ],
            ],
          ),
        ],
      ),
    );
  }

  static String _unknownReason(PresenceState s) {
    if (s.isPaused) return '你已暂停分享';
    final partner = s.partner;
    if (partner == null) return '等待 TA 的消息';
    if (partner.paused) return 'TA 暂停了分享';
    if (partner.point == null) return 'TA 没有分享位置';
    return '正在获取我的位置';
  }

  static (IconData, String) _sky(int hour) => switch (hour) {
        >= 5 && < 8 => (Icons.wb_twilight_rounded, '清晨'),
        >= 8 && < 12 => (Icons.wb_sunny_rounded, '上午'),
        >= 12 && < 17 => (Icons.wb_sunny_outlined, '午后'),
        >= 17 && < 19 => (Icons.wb_twilight_rounded, '傍晚'),
        >= 19 && < 23 => (Icons.nightlight_round, '夜晚'),
        _ => (Icons.bedtime_rounded, '深夜'),
      };
}

class _ConnectionLine extends StatelessWidget {
  const _ConnectionLine({required this.state});

  final PresenceState state;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final (color, label) = switch (state.connection) {
      SyncConnection.online when state.partnerViewing => (t.berry, 'TA 正在看你'),
      SyncConnection.online => (t.jade, '已连接'),
      SyncConnection.connecting => (t.inkSoft, '连接中'),
      SyncConnection.offline => (t.inkSoft, '未连接'),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(fontSize: 12, color: t.inkSoft)),
      ],
    );
  }
}

class _MapTools extends StatelessWidget {
  const _MapTools({
    required this.onRecenter,
    required this.source,
    required this.onSwitchSource,
  });

  final VoidCallback onRecenter;
  final MapTileSource source;
  final VoidCallback onSwitchSource;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 4, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Text(source.attribution,
                style: TextStyle(fontSize: 10, color: t.inkSoft)),
          ),
          for (final (icon, label, action) in [
            (Icons.layers_outlined, '切换底图，当前为${source.name}', onSwitchSource),
            (Icons.center_focus_strong_rounded, '回到我们', onRecenter),
          ])
            Padding(
              padding: const EdgeInsets.only(left: 10),
              child: IslandCard(
                frosted: true,
                radius: 24,
                padding: EdgeInsets.zero,
                child: IconButton(
                  tooltip: label,
                  onPressed: action,
                  color: t.ink,
                  icon: Icon(icon, size: 20),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// === 双人气泡 ===

enum _BubbleStand { above, below, none }

class _PersonBubble extends StatefulWidget {
  const _PersonBubble({
    super.key,
    required this.name,
    required this.color,
    required this.onColor,
    required this.badge,
    required this.mood,
    required this.stand,
    required this.pulse,
  });

  final String name;
  final Color color;
  final Color onColor;
  final String? badge;
  final String? mood;

  /// 气泡相对地图坐标点的方位。
  final _BubbleStand stand;

  /// 每次递增播放一次心跳波纹。
  final int pulse;

  @override
  State<_PersonBubble> createState() => _PersonBubbleState();
}

class _PersonBubbleState extends State<_PersonBubble>
    with SingleTickerProviderStateMixin {
  late final _ripple = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );

  @override
  void didUpdateWidget(_PersonBubble old) {
    super.didUpdateWidget(old);
    if (old.pulse != widget.pulse) _ripple.forward(from: 0);
  }

  @override
  void dispose() {
    _ripple.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final parts = [
      if (widget.mood case final mood?) _moodBubble(t, mood),
      const SizedBox(height: 6),
      _avatar(t),
      if (widget.stand != _BubbleStand.none) ...[
        const SizedBox(height: 5),
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: widget.color,
            shape: BoxShape.circle,
            border: Border.all(color: t.islandSolid, width: 2),
          ),
        ),
      ],
    ];
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: widget.stand == _BubbleStand.below
            ? parts.reversed.toList()
            : parts,
      ),
    );
  }

  Widget _moodBubble(SoftIsland t, String mood) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: t.islandSolid,
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
                color: t.shadow, blurRadius: 12, offset: const Offset(0, 4)),
          ],
        ),
        child: Text(
          mood,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13, height: 1.3, color: t.ink),
        ),
      );

  Widget _avatar(SoftIsland t) => Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: CustomPaint(painter: _RipplePainter(_ripple, widget.color)),
          ),
          ScaleTransition(
            scale: TweenSequence([
              TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.16), weight: 10),
              TweenSequenceItem(tween: Tween(begin: 1.16, end: 1.0), weight: 12),
              TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.1), weight: 10),
              TweenSequenceItem(tween: Tween(begin: 1.1, end: 1.0), weight: 14),
              TweenSequenceItem(tween: ConstantTween(1.0), weight: 54),
            ]).animate(_ripple),
            child: Container(
              width: 58,
              height: 58,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: t.islandSolid, width: 3),
                // 左上受光、右下背光，形成球面立体感。
                gradient: RadialGradient(
                  center: const Alignment(-0.45, -0.55),
                  radius: 1.1,
                  colors: [
                    Color.lerp(widget.color, Colors.white, 0.45)!,
                    widget.color,
                    Color.lerp(widget.color, Colors.black, 0.18)!,
                  ],
                  stops: const [0, 0.55, 1],
                ),
                boxShadow: [
                  BoxShadow(
                    color: widget.color.withValues(alpha: 0.38),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Text(
                widget.name,
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: widget.onColor),
              ),
            ),
          ),
          if (widget.badge case final badge?)
            Positioned(
              right: -8,
              bottom: -4,
              child: Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: t.islandSolid,
                  shape: BoxShape.circle,
                  boxShadow: [BoxShadow(color: t.shadow, blurRadius: 6)],
                ),
                child: Text(badge,
                    style: const TextStyle(fontSize: 14, height: 1.2)),
              ),
            ),
        ],
      );
}

class _RipplePainter extends CustomPainter {
  _RipplePainter(this.animation, this.color) : super(repaint: animation);

  final Animation<double> animation;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!animation.isAnimating) return;
    for (var ring = 0; ring < 3; ring++) {
      final t = (animation.value * 1.5 - ring * 0.22).clamp(0.0, 1.0);
      if (t == 0 || t == 1) continue;
      final eased = Curves.easeOutCubic.transform(t);
      canvas.drawCircle(
        size.center(Offset.zero),
        size.width / 2 * (1 + eased * 1.8),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5 * (1 - t) + 1
          ..color = color.withValues(alpha: 0.55 * (1 - t)),
      );
    }
  }

  @override
  bool shouldRepaint(_RipplePainter old) =>
      old.animation != animation || old.color != color;
}

// === 底部抽屉 ===

class _DrawerNotice extends StatelessWidget {
  const _DrawerNotice({
    required this.title,
    required this.message,
    required this.action,
    required this.onAction,
  });

  final String title;
  final String message;
  final String action;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title,
              style: TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w600, color: t.ink)),
          const SizedBox(height: 6),
          Text(message,
              style: TextStyle(fontSize: 14, height: 1.5, color: t.inkSoft)),
          const SizedBox(height: 16),
          FilledButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }
}

class _PresenceDrawer extends ConsumerWidget {
  const _PresenceDrawer({
    required this.state,
    required this.now,
    required this.expanded,
    required this.onExpandedChanged,
    required this.onNudge,
  });

  static const _moods = [
    '想你了 🥺',
    '在忙 💼',
    '吃饭中 🍚',
    '困了 😴',
    '好开心 ✨',
    '求抱抱 🤗',
  ];

  final PresenceState state;
  final DateTime now;
  final bool expanded;
  final ValueChanged<bool> onExpandedChanged;
  final ValueChanged<NudgeKind> onNudge;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    return IslandCard(
      frosted: true,
      padding: EdgeInsets.zero,
      child: AnimatedSize(
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: SingleChildScrollView(
          physics: expanded ? null : const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _handle(t),
              ?_notice(context, ref),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      key: const ValueKey('nudge-heartbeat'),
                      onPressed: () => onNudge(NudgeKind.heartbeat),
                      icon: const Icon(Icons.favorite_rounded, size: 18),
                      label: const Text('传心跳'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('nudge-poke'),
                      onPressed: () => onNudge(NudgeKind.poke),
                      icon: const Icon(Icons.touch_app_rounded, size: 18),
                      label: const Text('戳一下'),
                    ),
                  ),
                ],
              ),
              if (expanded) ...[
                ..._microStates(t),
                ..._moodPicker(context, ref, t),
                _sectionTitle(t, 'TA 眼中的我'),
                Text(
                  state.isPaused
                      ? '已暂停分享'
                      : sharedSnapshot(state).summary.replaceFirst('TA 在线', '仅显示在线'),
                  style: TextStyle(fontSize: 14, height: 1.5, color: t.ink),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _handle(SoftIsland t) {
    final partner = state.partner;
    final updatedAt = partner?.updatedAt;
    final detail = [
      ?partner?.place,
      if (updatedAt != null) _formatAgo(updatedAt, now),
    ].join(' · ');
    return Semantics(
      button: true,
      label: expanded ? '收起详情' : '展开详情',
      child: GestureDetector(
        key: const ValueKey('drawer-handle'),
        behavior: HitTestBehavior.opaque,
        onTap: () => onExpandedChanged(!expanded),
        onVerticalDragEnd: (details) {
          final velocity = details.primaryVelocity ?? 0;
          if (velocity.abs() > 80) onExpandedChanged(velocity < 0);
        },
        child: Column(
          children: [
            Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: t.inkSoft.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _headline(partner),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: t.ink),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        detail.isEmpty ? 'TA 打开应用后会出现在这里' : detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: t.inkSoft),
                      ),
                    ],
                  ),
                ),
                Icon(
                  expanded
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.keyboard_arrow_up_rounded,
                  color: t.inkSoft,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _headline(PresenceSnapshot? partner) {
    if (partner == null) return '正在等待 TA 的消息';
    if (partner.paused) return 'TA 暂停了分享';
    if (partner.screenOn == false) return 'TA 的手机已息屏';
    if (partner.locked == true) return 'TA 的手机已锁屏';
    final name = partner.appName;
    if (name == null) return 'TA 在线';
    final minutes = partner.appDuration(now)?.inMinutes ?? 0;
    final duration = minutes < 1
        ? ''
        : minutes < 60
            ? ' · $minutes 分钟'
            : ' · ${minutes ~/ 60} 小时 ${minutes % 60} 分';
    return '${partner.appSemantics!.emoji} $name$duration';
  }

  /// 需要用户处理的事项：暂停中，或定位不可用。
  Widget? _notice(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    final notifier = ref.read(presenceProvider.notifier);
    final (String message, String action, Future<void> Function() onTap) notice;
    if (state.pausedUntil case final until?) {
      notice = (
        '你已暂停分享，${DateFormat('HH:mm').format(until)} 自动恢复',
        '现在恢复',
        notifier.resumeSharing,
      );
    } else {
      final companion = ref.read(companionChannelProvider);
      switch (state.locationAccess) {
        case LocationAccess.denied:
          notice = ('开启定位后才能看到彼此的距离', '开启', notifier.requestLocationAccess);
        case LocationAccess.deniedForever:
          notice = (
            '定位权限已被关闭，请在系统设置中开启',
            '去设置',
            () => companion.openPermissionSettings('app'),
          );
        case LocationAccess.serviceDisabled:
          notice = (
            '手机的定位服务未打开',
            '去打开',
            () => companion.openPermissionSettings('locationService'),
          );
        case LocationAccess.unknown:
        case LocationAccess.granted:
          return null;
      }
    }
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(14, 2, 4, 2),
      decoration: BoxDecoration(
        color: t.well,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(notice.$1, style: TextStyle(fontSize: 13, color: t.ink)),
          ),
          TextButton(
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              try {
                await notice.$3();
              } catch (e) {
                showIslandToast(messenger, describeError(e));
              }
            },
            child: Text(notice.$2),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(SoftIsland t, String text) => Padding(
        padding: const EdgeInsets.only(top: 20, bottom: 10),
        child: Text(text,
            style: TextStyle(
                fontSize: 13, fontWeight: FontWeight.w600, color: t.inkSoft)),
      );

  List<Widget> _microStates(SoftIsland t) {
    final p = state.partner;
    if (p == null || p.paused) return const [];
    final charging = p.charging == true;
    final items = [
      if (p.battery case final level?)
        (
          charging
              ? Icons.battery_charging_full_rounded
              : level <= 20
                  ? Icons.battery_alert_rounded
                  : Icons.battery_5_bar_rounded,
          '电量 $level%${charging ? ' · 充电中' : ''}',
          !charging && level <= 20 ? t.danger : t.jade,
        ),
      if (p.silent case final silent?)
        (
          silent ? Icons.notifications_off_rounded : Icons.notifications_rounded,
          silent ? '静音中' : '铃声开启',
          t.jade,
        ),
      if (p.headphones == true) (Icons.headphones_rounded, '戴着耳机', t.jade),
      if (p.place case final place?) (Icons.place_rounded, place, t.berry),
    ];
    if (items.isEmpty) return const [];
    return [
      _sectionTitle(t, 'TA 的微状态'),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final (icon, label, color) in items)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: t.well,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 16, color: color),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: t.ink,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    ];
  }

  List<Widget> _moodPicker(BuildContext context, WidgetRef ref, SoftIsland t) {
    final mine = state.myMood;
    void set(String text) => ref.read(presenceProvider.notifier).setMood(text);
    return [
      _sectionTitle(t, '挂个心情给 TA 看'),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final mood in _moods)
            ChoiceChip(
              label: Text(mood),
              selected: mine == mood,
              onSelected: (selected) => set(selected ? mood : ''),
            ),
          if (mine != null && !_moods.contains(mine))
            InputChip(
              label: Text(mine),
              selected: true,
              onDeleted: () => set(''),
              deleteButtonTooltipMessage: '取下心情',
            ),
          ActionChip(
            label: const Text('自己写'),
            avatar: Icon(Icons.edit_rounded, size: 16, color: t.ink),
            onPressed: () async {
              final text = await showIslandInput(context,
                  title: '此刻的心情', hint: '想对 TA 说点什么', maxLength: 40);
              if (text != null && text.isNotEmpty && context.mounted) set(text);
            },
          ),
        ],
      ),
    ];
  }
}
