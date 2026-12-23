import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../core/theme/soft_island_theme.dart';
import '../models/presence_models.dart';
import '../providers/presence_provider.dart';
import '../providers/shared_sync_provider.dart';
import 'now_screen.dart' show sharedSnapshot;

/// 守护权限自检结果，回到前台时重新检查。原生侧不可用时为空。
final guardPermissionsProvider = FutureProvider<Map<String, bool>>(
    (ref) => ref.watch(companionChannelProvider).checkPermissions());

/// 「我们」：配对、隐私、陪伴看台与守护权限。
class UsScreen extends ConsumerStatefulWidget {
  const UsScreen({super.key, this.placesRequest = 0});

  /// 变化时滚动到「常去的地方」。
  final int placesRequest;

  @override
  ConsumerState<UsScreen> createState() => _UsScreenState();
}

class _UsScreenState extends ConsumerState<UsScreen> {
  final _placesKey = GlobalKey();

  @override
  void didUpdateWidget(UsScreen old) {
    super.didUpdateWidget(old);
    if (old.placesRequest == widget.placesRequest) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _placesKey.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: 0.1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(presenceProvider);
    final state = async.valueOrNull;
    return IslandCanvas(
      child: SafeArea(
        bottom: false,
        child: ListView(
          // 卡片不多，全部提前布局，才能直接滚动到指定的一张。
          cacheExtent: 10000,
          padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom + 20),
          children: [
            const IslandHeader(title: '我们', caption: '彼此看见，也各有分寸'),
            if (state != null)
              for (final section in [
                state.isPaired
                    ? _PairedCard(state: state)
                    : _PairingCard(state: state),
                _PrivacyCard(state: state),
                _BlockedAppsCard(state: state),
                _PlacesCard(key: _placesKey, state: state),
                _CompanionCard(state: state),
                const _GuardCard(),
                const _AppearanceCard(),
              ])
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                  child: section,
                )
            else if (async.hasError)
              IslandPlaceholder(
                icon: Icons.cloud_off_rounded,
                title: '没能读取配对与隐私设置',
                message: describeError(async.error!),
                actionLabel: '重试',
                onAction: () => ref.invalidate(presenceProvider),
              )
            else
              const Padding(
                padding: EdgeInsets.all(60),
                child: Center(child: CircularProgressIndicator()),
              ),
          ],
        ),
      ),
    );
  }
}

/// 执行操作并在失败时提示，返回是否成功。
Future<bool> _guarded(
  BuildContext context,
  Future<void> Function() action, {
  String? success,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    await action();
  } catch (e) {
    if (messenger.mounted) showIslandToast(messenger, describeError(e));
    return false;
  }
  if (messenger.mounted && success != null) showIslandToast(messenger, success);
  return true;
}

class _Section extends StatelessWidget {
  const _Section({
    required this.title,
    required this.children,
    this.description,
  });

  final String title;
  final String? description;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return IslandCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title,
              style: TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w600, color: t.ink)),
          if (description != null) ...[
            const SizedBox(height: 4),
            _Note(description!),
          ],
          const SizedBox(height: 16),
          ...children,
        ],
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(text,
      style: TextStyle(
          fontSize: 13, height: 1.5, color: SoftIsland.of(context).inkSoft));
}

// === 配对 ===

class _PairedCard extends ConsumerWidget {
  const _PairedCard({required this.state});

  final PresenceState state;

  Future<void> _unpair(BuildContext context, WidgetRef ref) async {
    final confirmed = await confirmIsland(
      context,
      title: '解除和 TA 的配对？',
      message: '双方会立即停止分享，服务器上的状态和共享的纪念日、心愿也会清除。两台手机上现有的纪念日和心愿都会保留，之后各自修改不再同步。',
      action: '解除配对',
    );
    if (!confirmed || !context.mounted) return;
    await _guarded(context, ref.read(presenceProvider.notifier).unpair,
        success: '已解除配对');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    Widget dot(String name, Color color, Color onColor) => Container(
          width: 52,
          height: 52,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          child: Text(name,
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w700, color: onColor)),
        );
    return IslandCard(
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              dot('我', t.jade, t.islandSolid),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Icon(Icons.favorite_rounded, color: t.berry, size: 22),
              ),
              dot('TA', t.berry, t.onBerry),
            ],
          ),
          const SizedBox(height: 14),
          Text('已和 TA 连在一起',
              style: TextStyle(
                  fontSize: 18, fontWeight: FontWeight.w600, color: t.ink)),
          const SizedBox(height: 4),
          _Note(switch (state.connection) {
            SyncConnection.online => '实时同步中',
            SyncConnection.connecting => '正在连接服务器',
            SyncConnection.offline => '暂时没有连上服务器，会自动重试',
          }),
          if (_sharedNote(ref.watch(sharedSyncProvider)) case final note?)
            _Note(note),
          const SizedBox(height: 8),
          TextButton(
            key: const ValueKey('unpair'),
            style: TextButton.styleFrom(foregroundColor: t.danger),
            onPressed: () => _unpair(context, ref),
            child: const Text('解除配对'),
          ),
        ],
      ),
    );
  }
}

/// 纪念日与心愿的同步状态，没有值得提示的内容时为 null。
String? _sharedNote(SharedSyncStatus status) {
  if (status.error case final error?) return error;
  if (status.syncing) return '正在同步纪念日和心愿';
  if (status.syncedAt != null) return '纪念日和心愿已与 TA 同步';
  return null;
}

class _PairingCard extends ConsumerStatefulWidget {
  const _PairingCard({required this.state});

  final PresenceState state;

  @override
  ConsumerState<_PairingCard> createState() => _PairingCardState();
}

class _PairingCardState extends ConsumerState<_PairingCard> {
  late final _serverCtrl = TextEditingController(text: widget.state.serverUrl);
  final _codeCtrl = TextEditingController();
  bool _busy = false;
  late bool _editingServer = widget.state.serverUrl == null;

  @override
  void dispose() {
    _serverCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  Future<bool> _run(Future<void> Function() action) async {
    if (_busy) return false;
    setState(() => _busy = true);
    final ok = await _guarded(context, action);
    if (mounted) setState(() => _busy = false);
    return ok;
  }

  Future<void> _saveServer() async {
    final saved = await _run(() => ref
        .read(presenceProvider.notifier)
        .setServerUrl(_serverCtrl.text));
    if (saved && mounted) setState(() => _editingServer = false);
  }

  /// 配对会合并双方全部内容，换人配对时也包括上次配对留下的，先征得同意。
  Future<bool> _confirmSharing() async {
    final confirmed = await confirmIsland(
      context,
      title: '和 TA 共享本机内容？',
      message: '配对后，这台手机上现有的全部纪念日、心愿和分类都会共享给对方，包括以前和别人配对时留下的。不想共享的内容请先删除。',
      action: '同意并继续',
    );
    return confirmed && mounted;
  }

  Future<void> _createInvite() async {
    if (_busy) return;
    // 重新生成时已经同意过。
    if (widget.state.invite == null && !await _confirmSharing()) return;
    await _run(ref.read(presenceProvider.notifier).createInvite);
  }

  Future<void> _join() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_busy || _codeCtrl.text.length != 6) return;
    if (!await _confirmSharing()) return;
    await _run(
        () => ref.read(presenceProvider.notifier).joinWithCode(_codeCtrl.text));
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    if (_editingServer) {
      return _Section(
        title: '先连接你们的服务器',
        description: '位置、状态以及共享的纪念日和心愿只经过你们自己部署的服务器，两个人需要填写同一个地址。',
        children: [
          TextField(
            key: const ValueKey('server-url'),
            controller: _serverCtrl,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
                hintText: 'https://', fillColor: t.well),
            onSubmitted: (_) => _saveServer(),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _busy ? null : _saveServer,
            child: const Text('保存地址'),
          ),
        ],
      );
    }

    final invite = widget.state.invite;
    return _Section(
      title: '和 TA 配对',
      description: '一个人生成配对码，另一个人输入即可。配对后，本机现有的全部纪念日、心愿和分类都会共享给对方，包括以前配对留下的。',
      children: [
        if (invite != null) ...[
          _InviteCode(key: ValueKey(invite.code), invite: invite),
          const SizedBox(height: 12),
        ],
        FilledButton(
          key: const ValueKey('create-invite'),
          onPressed: _busy ? null : _createInvite,
          child: Text(invite == null ? '生成配对码' : '重新生成'),
        ),
        const SizedBox(height: 20),
        TextField(
          key: const ValueKey('pair-code'),
          controller: _codeCtrl,
          keyboardType: TextInputType.number,
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(6),
          ],
          textAlign: TextAlign.center,
          style: numeralStyle(size: 24, color: t.ink, letterSpacing: 8),
          decoration: InputDecoration(
            hintText: 'TA 的 6 位配对码',
            hintStyle: TextStyle(
                fontSize: 15, letterSpacing: 0, color: t.inkSoft),
            fillColor: t.well,
          ),
          onSubmitted: (_) => _join(),
        ),
        const SizedBox(height: 12),
        ValueListenableBuilder(
          valueListenable: _codeCtrl,
          builder: (_, value, _) => OutlinedButton(
            key: const ValueKey('join-pair'),
            onPressed: _busy || value.text.length != 6 ? null : _join,
            child: const Text('加入 TA'),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: _Note('服务器：${widget.state.serverUrl ?? ''}')),
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() => _editingServer = true),
              child: const Text('更换'),
            ),
          ],
        ),
      ],
    );
  }
}

/// 配对码与剩余有效时间。
class _InviteCode extends StatefulWidget {
  const _InviteCode({super.key, required this.invite});

  final PairInvite invite;

  @override
  State<_InviteCode> createState() => _InviteCodeState();
}

class _InviteCodeState extends State<_InviteCode> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final left = widget.invite.expiresAt.difference(DateTime.now());
    final expired = left <= Duration.zero;
    final seconds = (left.inSeconds % 60).toString().padLeft(2, '0');
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      decoration: BoxDecoration(
        color: t.well,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        children: [
          FittedBox(
            child: Text(
              widget.invite.code,
              style: numeralStyle(
                size: 40,
                color: expired ? t.inkSoft : t.berry,
                weight: FontWeight.w700,
                letterSpacing: 10,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(
                child: Text(
                  expired ? '已过期，请重新生成' : '等待 TA 加入 · ${left.inMinutes}:$seconds',
                  style: TextStyle(
                    fontSize: 13,
                    color: t.inkSoft,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (!expired)
                TextButton(
                  onPressed: () => _guarded(
                    context,
                    () => Clipboard.setData(
                        ClipboardData(text: widget.invite.code)),
                    success: '配对码已复制',
                  ),
                  child: const Text('复制'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

// === 隐私 ===

class _PrivacyCard extends ConsumerWidget {
  const _PrivacyCard({required this.state});

  final PresenceState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    final settings = state.settings;
    const options = {
      PrivacyLevel.exact: '精确',
      PrivacyLevel.fuzzy: '模糊',
      PrivacyLevel.hidden: '隐藏',
    };
    void update(PresenceSettings Function(PresenceSettings) change) =>
        unawaited(_guarded(context,
            () => ref.read(presenceProvider.notifier).updateSettings(change)));

    Widget row(
      String label,
      String hint,
      PrivacyLevel value,
      ValueChanged<PrivacyLevel> onChanged,
    ) =>
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(label,
                style: TextStyle(
                    fontSize: 14, fontWeight: FontWeight.w600, color: t.ink)),
            const SizedBox(height: 8),
            IslandSegmented(
              key: ValueKey('privacy-$label'),
              options: options,
              value: value,
              onChanged: onChanged,
            ),
            const SizedBox(height: 6),
            _Note(hint),
          ],
        );

    return _Section(
      title: '分享到什么程度',
      description: '脱敏在离开这台手机之前完成，服务器和 TA 都拿不到更细的信息。',
      children: [
        row(
          '位置',
          switch (settings.locationPrivacy) {
            PrivacyLevel.exact => 'TA 能看到你的准确位置',
            PrivacyLevel.fuzzy => 'TA 只能看到约 1 公里范围',
            PrivacyLevel.hidden => 'TA 看不到你的位置和距离',
          },
          settings.locationPrivacy,
          (level) => update((s) => s.copyWith(locationPrivacy: level)),
        ),
        const SizedBox(height: 18),
        row(
          '正在使用的应用',
          switch (settings.appPrivacy) {
            PrivacyLevel.exact => 'TA 能看到具体的应用名称',
            PrivacyLevel.fuzzy => 'TA 只能看到「聊天」「听音乐」这样的分类',
            PrivacyLevel.hidden => 'TA 看不到你在用什么应用',
          },
          settings.appPrivacy,
          (level) => update((s) => s.copyWith(appPrivacy: level)),
        ),
        const SizedBox(height: 18),
        const _Note('默契同频需要双方的应用都设为「精确」，见面提示需要双方的位置都设为「精确」，都只在各自手机上计算。'),
      ],
    );
  }
}

// 列表只在选择面板打开期间保留。展示已有名单时只查对应的应用名。
final _launchableAppsProvider =
    FutureProvider.autoDispose<Map<String, String>?>(
        (ref) => ref.watch(companionChannelProvider).getLaunchableApps());
final _appNameProvider = FutureProvider.autoDispose.family<String?, String>(
    (ref, package) => ref.watch(companionChannelProvider).getAppName(package));

class _BlockedAppsCard extends ConsumerWidget {
  const _BlockedAppsCard({required this.state});

  final PresenceState state;

  static const _names = {
    'com.eg.android.AlipayGphone': '支付宝',
    'com.unionpay': '云闪付',
    'com.icbc': '工商银行',
    'com.chinamworld.main': '建设银行',
    'com.android.bankabc': '农业银行',
    'com.chinamworld.bocmbci': '中国银行',
    'cmb.pb': '招商银行',
    'com.tencent.mm': '微信',
    'com.tencent.mobileqq': 'QQ',
    'com.taobao.taobao': '淘宝',
    'com.jingdong.app.mall': '京东',
    'com.xunmeng.pinduoduo': '拼多多',
    'com.ss.android.ugc.aweme': '抖音',
    'com.sina.weibo': '微博',
    'com.zhihu.android': '知乎',
    'tv.danmaku.bili': '哔哩哔哩',
  };

  static final _packagePattern =
      RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$');

  Future<void> _update(
    BuildContext context,
    WidgetRef ref,
    Set<String> Function(Set<String> current) change,
  ) =>
      _guarded(
        context,
        () => ref.read(presenceProvider.notifier).updateSettings((s) =>
            s.copyWith(blockedPackages: change(s.blockedPackages))),
      );

  Future<void> _add(BuildContext context, WidgetRef ref) async {
    final picked = await showIslandSheet<String>(
      context,
      builder: (_) => _AppPicker(
        blocked: state.settings.blockedPackages,
        device: state.device,
      ),
    );
    if (picked == null || !context.mounted) return;

    var package = picked;
    if (picked.isEmpty) {
      final input = await showIslandInput(context,
          title: '输入应用包名', hint: '例如 com.example.app');
      if (input == null || input.isEmpty || !context.mounted) return;
      if (!_packagePattern.hasMatch(input)) {
        showIslandToast(ScaffoldMessenger.of(context), '包名格式不正确');
        return;
      }
      package = input;
    }
    await _update(context, ref, (current) => {...current, package});
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return _Section(
      title: '敏感应用',
      description: '使用这些应用时，TA 只会看到「${PresenceSnapshot.maskedAppName}」。',
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final package in state.settings.blockedPackages)
              InputChip(
                label: Text(
                  _names[package] ??
                      ref.watch(_appNameProvider(package)).valueOrNull ??
                      package,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                deleteIcon: const Icon(Icons.close_rounded, size: 16),
                deleteButtonTooltipMessage: '移出敏感应用',
                onDeleted: () => _update(context, ref,
                    (current) => current.difference({package})),
              ),
            ActionChip(
              key: const ValueKey('add-blocked'),
              label: const Text('+ 添加'),
              onPressed: () => _add(context, ref),
            ),
          ],
        ),
      ],
    );
  }
}

class _AppPicker extends ConsumerStatefulWidget {
  const _AppPicker({required this.blocked, required this.device});

  final Set<String> blocked;
  final DevicePresence? device;

  @override
  ConsumerState<_AppPicker> createState() => _AppPickerState();
}

class _AppPickerState extends ConsumerState<_AppPicker> {
  String _query = '';

  Widget _appList(Map<String, String> apps) {
    final current = widget.device?.packageName;
    final matches = {
      ?current: widget.device?.appName ?? current,
      ...apps,
    }.entries.where((app) {
      return !widget.blocked.contains(app.key) &&
          (app.value.toLowerCase().contains(_query) ||
              app.key.toLowerCase().contains(_query));
    }).toList();
    if (matches.isEmpty) {
      return Center(child: _Note(_query.isEmpty ? '列表中的应用都已添加' : '没有匹配的应用'));
    }
    return ListView.builder(
      key: ValueKey(_query),
      padding: EdgeInsets.zero,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: matches.length,
      itemBuilder: (context, index) {
        final app = matches[index];
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(app.value, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(app.key, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Icon(Icons.add_rounded, color: SoftIsland.of(context).berry),
          onTap: () => Navigator.pop(context, app.key),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    final apps = ref.watch(_launchableAppsProvider);
    final available = apps.valueOrNull;
    final fallback = available == null || available.isEmpty;
    final height = MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('选择要保护的应用',
            style: TextStyle(
                fontSize: 18, fontWeight: FontWeight.w600, color: t.ink)),
        const SizedBox(height: 4),
        const _Note('应用列表仅在本机使用，不会上传。'),
        const SizedBox(height: 12),
        TextField(
          autocorrect: false,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search_rounded),
            hintText: '搜索应用名或包名',
            fillColor: t.well,
          ),
          onChanged: (value) =>
              setState(() => _query = value.trim().toLowerCase()),
        ),
        if (!apps.isLoading && fallback)
          Row(
            children: [
              Expanded(
                child: _Note(available == null
                    ? '无法读取应用列表，已显示常用应用。'
                    : '未读取到可启动的应用，已显示常用应用。'),
              ),
              TextButton(
                onPressed: () => ref.invalidate(_launchableAppsProvider),
                child: const Text('重试'),
              ),
            ],
          ),
        SizedBox(
          height: (height - 310).clamp(120.0, 420.0),
          child: apps.isLoading
              ? const Center(child: CircularProgressIndicator())
              : _appList(fallback ? _BlockedAppsCard._names : available),
        ),
        Center(
          child: TextButton(
            onPressed: () => Navigator.pop(context, ''),
            child: const Text('手动输入包名'),
          ),
        ),
      ],
    );
  }
}

/// 语义驻留点管理。
class _PlacesCard extends ConsumerWidget {
  const _PlacesCard({super.key, required this.state});

  final PresenceState state;

  Future<void> _add(
      BuildContext context, WidgetRef ref, PlaceKind kind) async {
    final fix = state.myFix;
    if (fix == null) {
      showIslandToast(
        ScaffoldMessenger.of(context),
        !state.isPaired
            ? '和 TA 配对后才会开始定位'
            : state.isPaused
                ? '已暂停分享，恢复后才会定位'
                : state.settings.locationPrivacy == PrivacyLevel.hidden
                    ? '位置设为「隐藏」时，在这里不会定位。请先切到「模糊」，添加后再改回来'
                    : '还没有取得当前位置，请稍后再试',
      );
      return;
    }
    var name = kind.label;
    if (kind == PlaceKind.other) {
      final input = await showIslandInput(context,
          title: '给这里起个名字', hint: '例如：常去的咖啡馆', maxLength: 20);
      if (input == null || input.isEmpty || !context.mounted) return;
      name = input;
    }
    final place = SemanticPlace(
        id: const Uuid().v4(), kind: kind, name: name, point: fix.point);
    await _guarded(
      context,
      () => ref.read(presenceProvider.notifier).updateSettings((s) =>
          s.copyWith(places: [
            // 家、公司、学校各保留一个，重新设置即替换。
            ...s.places
                .where((p) => kind == PlaceKind.other || p.kind != kind),
            place,
          ])),
      success: '已把当前位置记为「$name」',
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final places = state.settings.places;
    return _Section(
      title: '常去的地方',
      description: '到达时 TA 会看到地点名称。坐标只存在这台手机里；位置设为隐藏时，名称也不会分享，'
          '只有发起护航时 TA 会看到目的地名称和剩余距离。',
      children: [
        if (places.isNotEmpty) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final place in places)
                InputChip(
                  label: Text('${place.kind.emoji} ${place.name}'),
                  deleteIcon: const Icon(Icons.close_rounded, size: 16),
                  deleteButtonTooltipMessage: '删除地点',
                  onDeleted: () => _guarded(
                    context,
                    () => ref.read(presenceProvider.notifier).updateSettings(
                        (s) => s.copyWith(
                            places: s.places
                                .where((p) => p.id != place.id)
                                .toList())),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
        ],
        const _Note('把我现在的位置设为'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final kind in PlaceKind.values)
              ActionChip(
                label: Text(kind == PlaceKind.other ? '其他' : kind.label),
                onPressed: () => _add(context, ref, kind),
              ),
          ],
        ),
      ],
    );
  }
}

// === 陪伴看台 ===

class _CompanionCard extends ConsumerWidget {
  const _CompanionCard({required this.state});

  final PresenceState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    final notifier = ref.read(presenceProvider.notifier);
    final until = state.pausedUntil;
    final mood = state.partnerMood?.text;
    final summary = state.partner?.summary ?? '正在等待 TA 的消息';
    final text = mood == null ? summary : '“$mood” $summary';

    return _Section(
      title: '陪伴看台',
      description: !state.isPaired
          ? '配对后会常驻在通知栏，不用打开应用也能看到 TA。'
          : state.companionRunning
              ? '正在通知栏里陪着你，内容和下面一致。'
              : '看台没有运行，请检查通知权限后重新打开应用。',
      children: [
        Container(
          key: const ValueKey('companion-preview'),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: t.well,
            borderRadius: BorderRadius.circular(22),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.near_me_rounded, size: 20, color: t.berry),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('时光 · 陪伴看台',
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: t.ink)),
                    const SizedBox(height: 4),
                    Text(
                      !state.isPaired
                          ? '🎵 听音乐 · 电量 80%（示例）'
                          : until == null
                              ? text
                              : '已暂停分享我的状态 · $text',
                      style:
                          TextStyle(fontSize: 13, height: 1.4, color: t.ink),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (state.isPaired) ...[
          const SizedBox(height: 12),
          _Note(until == null
              ? 'TA 现在看到的我：${sharedSnapshot(state).summary.replaceFirst('TA 在线', '仅显示在线')}'
              : '已暂停分享，${DateFormat('HH:mm').format(until)} 自动恢复'),
          const SizedBox(height: 12),
          if (until != null)
            FilledButton(
              key: const ValueKey('resume-sharing'),
              onPressed: () => _guarded(context, notifier.resumeSharing),
              child: const Text('现在恢复分享'),
            )
          else
            Row(
              children: [
                for (final duration in PauseDuration.values) ...[
                  if (duration != PauseDuration.values.first)
                    const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton(
                      key: ValueKey('pause-${duration.name}'),
                      onPressed: () => _guarded(
                          context, () => notifier.pauseSharing(duration)),
                      child: Text('暂停 ${duration.label}'),
                    ),
                  ),
                ],
              ],
            ),
        ],
      ],
    );
  }
}

// === 守护权限 ===

class _GuardCard extends ConsumerWidget {
  const _GuardCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = SoftIsland.of(context);
    final permissions = ref.watch(guardPermissionsProvider).valueOrNull;
    if (permissions == null || permissions.isEmpty) {
      return _Section(
        title: '守护权限',
        children: [
          _Note(permissions == null ? '正在检查…' : '当前设备暂时无法自检'),
        ],
      );
    }

    final companion = ref.read(companionChannelProvider);
    Future<void> open(String type) => companion.openPermissionSettings(type);
    Future<void> requestLocation() async {
      final access =
          await ref.read(presenceProvider.notifier).requestLocationAccess();
      if (access == LocationAccess.deniedForever) await open('app');
    }

    bool granted(String key) => permissions[key] ?? false;
    final fine = granted('fineLocation');
    final coarse = granted('coarseLocation');
    final items = [
      (
        '定位',
        fine
            ? '已允许精确定位'
            : coarse
                ? '仅允许大致位置，距离会有偏差'
                : '用来计算你们的距离',
        fine,
        coarse ? () => open('app') : requestLocation,
      ),
      (
        '定位服务',
        '手机的定位总开关',
        granted('locationServiceEnabled'),
        () => open('locationService'),
      ),
      (
        '使用情况访问',
        '用来识别正在使用的应用',
        granted('usageAccess'),
        () => open('usageAccess'),
      ),
      (
        '通知',
        '陪伴看台、护航与纪念日提醒需要它',
        granted('notifications'),
        () => open('notifications'),
      ),
      (
        '后台不受限',
        '避免系统省电时中断陪伴',
        granted('ignoringBatteryOptimizations'),
        () => open('batteryOptimization'),
      ),
    ];
    final missing = items.where((item) => !item.$3).length;

    return _Section(
      title: '守护权限',
      description: missing == 0 ? '一切就绪，陪伴不会中断。' : '还有 $missing 项需要处理。',
      children: [
        for (final (title, hint, ok, onFix) in items)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Icon(
                  ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                  size: 22,
                  color: ok ? t.jade : t.berry,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: TextStyle(fontSize: 15, color: t.ink)),
                      _Note(hint),
                    ],
                  ),
                ),
                if (ok)
                  const SizedBox(height: 48)
                else
                  TextButton(
                    onPressed: () async {
                      await _guarded(context, onFix);
                      if (context.mounted) {
                        ref.invalidate(guardPermissionsProvider);
                      }
                    },
                    child: const Text('去开启'),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _AppearanceCard extends ConsumerWidget {
  const _AppearanceCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) => _Section(
        title: '外观',
        children: [
          IslandSegmented(
            options: const {
              ThemeMode.system: '跟随系统',
              ThemeMode.light: '日间',
              ThemeMode.dark: '夜间',
            },
            value: ref.watch(appearanceProvider),
            onChanged: (mode) =>
                ref.read(appearanceProvider.notifier).select(mode),
          ),
          const SizedBox(height: 16),
          const Center(child: _Note('时光 · DayDrift')),
        ],
      );
}
