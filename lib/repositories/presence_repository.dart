import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/presence_models.dart';

/// 配对凭证、隐私设置、暂停状态、行程与见面提示的本地持久化。
class PresenceRepository {
  static const _credentialsKey = 'presence_credentials';
  static const _settingsKey = 'presence_settings';
  static const _pausedUntilKey = 'presence_paused_until';
  static const _serverUrlKey = 'server_url';
  static const _tripKey = 'presence_trip';
  static const _encounterKey = 'presence_encounter';
  static const _tripAlertsKey = 'presence_trip_alerts';

  /// 旧版「TA在干嘛」的无鉴权登录信息。
  static const _legacyPairKey = 'pair_data';

  Future<PairCredentials?> loadCredentials() async {
    final raw = (await SharedPreferences.getInstance()).getString(_credentialsKey);
    if (raw == null) return null;
    return PairCredentials.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<void> saveCredentials(PairCredentials? credentials) =>
      _write((prefs) => credentials == null
          ? prefs.remove(_credentialsKey)
          : prefs.setString(_credentialsKey, jsonEncode(credentials.toJson())));

  /// 数据损坏时直接抛错，不回退到默认值，避免放宽用户设定的隐私粒度。
  Future<PresenceSettings> loadSettings() async {
    final raw = (await SharedPreferences.getInstance()).getString(_settingsKey);
    if (raw == null) return const PresenceSettings();
    return PresenceSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<void> saveSettings(PresenceSettings settings) => _write(
      (prefs) => prefs.setString(_settingsKey, jsonEncode(settings.toJson())));

  /// 暂停截止时间，已过期视为未暂停。
  Future<DateTime?> loadPausedUntil() async {
    final ms = (await SharedPreferences.getInstance()).getInt(_pausedUntilKey);
    if (ms == null) return null;
    final until = DateTime.fromMillisecondsSinceEpoch(ms);
    return until.isAfter(DateTime.now()) ? until : null;
  }

  Future<void> savePausedUntil(DateTime? until) => _write((prefs) => until == null
      ? prefs.remove(_pausedUntilKey)
      : prefs.setInt(_pausedUntilKey, until.millisecondsSinceEpoch));

  /// 沿用旧版保存的服务器地址；不符合安全要求的地址视为未设置。
  Future<String?> loadServerUrl() async {
    final raw = (await SharedPreferences.getInstance()).getString(_serverUrlKey);
    if (raw == null) return null;
    try {
      return normalizeServerUrl(raw);
    } on FormatException {
      return null;
    }
  }

  Future<void> saveServerUrl(String url) =>
      _write((prefs) => prefs.setString(_serverUrlKey, url));

  Future<void> removeLegacyData() => _write((prefs) => prefs.remove(_legacyPairKey));

  Future<TripRecord?> loadTrip() => _loadJson(_tripKey, TripRecord.fromJson);

  Future<void> saveTrip(TripRecord? record) =>
      _saveJson(_tripKey, record?.toJson());

  Future<EncounterMemory?> loadEncounter() =>
      _loadJson(_encounterKey, EncounterMemory.fromJson);

  Future<void> saveEncounter(EncounterMemory? memory) =>
      _saveJson(_encounterKey, memory?.toJson());

  Future<TripAlertMemory?> loadTripAlerts() =>
      _loadJson(_tripAlertsKey, TripAlertMemory.fromJson);

  Future<void> saveTripAlerts(TripAlertMemory? memory) =>
      _saveJson(_tripAlertsKey, memory?.toJson());

  /// 这些数据与隐私设置无关，损坏时按没有处理，不影响其他功能启动。
  Future<T?> _loadJson<T>(
    String key,
    T Function(Map<String, dynamic> json) parse,
  ) async {
    final raw = (await SharedPreferences.getInstance()).getString(key);
    if (raw == null) return null;
    try {
      return parse(jsonDecode(raw) as Map<String, dynamic>);
    } catch (e) {
      debugPrint('忽略损坏的本地数据 $key：${e.runtimeType}');
      return null;
    }
  }

  Future<void> _saveJson(String key, Map<String, dynamic>? json) =>
      _write((prefs) => json == null
          ? prefs.remove(key)
          : prefs.setString(key, jsonEncode(json)));

  /// 写入失败时抛错，并丢弃 SharedPreferences 内存中尚未落盘的值，避免后续误读。
  Future<void> _write(
    Future<bool> Function(SharedPreferences prefs) operation,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    var saved = false;
    try {
      saved = await operation(prefs);
    } finally {
      if (!saved) await prefs.reload();
    }
    if (!saved) throw StateError('本地数据保存失败');
  }
}

/// 校验并规整服务器地址。令牌与位置不能明文经过公网，因此 http 仅限本机和内网。
String normalizeServerUrl(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null ||
      !(uri.isScheme('https') || uri.isScheme('http')) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw const FormatException('请输入以 https:// 开头的服务器地址');
  }
  if (uri.isScheme('http') && !_isPrivateHost(uri.host)) {
    throw const FormatException('公网服务器必须使用 https://');
  }
  return uri.toString().replaceFirst(RegExp(r'/+$'), '');
}

bool _isPrivateHost(String host) {
  if (host == 'localhost' || host.endsWith('.local')) return true;
  final address = InternetAddress.tryParse(host);
  if (address == null) return false;
  if (address.isLoopback || address.isLinkLocal) return true;
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv6) return bytes[0] & 0xFE == 0xFC;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] & 0xF0 == 16) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      // 100.64.0.0/10，常见于组网工具。
      (bytes[0] == 100 && bytes[1] & 0xC0 == 64);
}
