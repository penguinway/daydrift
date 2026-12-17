import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/event_model.dart';

class EventsRepository {
  static const _key = 'events';

  Future<List<EventModel>> loadEvents() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return [];
    final list = jsonDecode(raw) as List<dynamic>;
    return list.map((e) => EventModel.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<void> saveEvents(List<EventModel> events) async {
    final raw = jsonEncode(events.map((e) => e.toJson()).toList());
    await _write((prefs) => prefs.setString(_key, raw));
  }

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
