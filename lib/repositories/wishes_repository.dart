import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/wish_model.dart';

class WishesRepository {
  static const _key = 'wishes_data';
  static const _categoriesKey = 'wish_categories';
  static const defaultCategories = ['旅行', '美食', '体验', '购物', '学习'];

  Future<List<WishModel>> loadWishes() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return [];
    final list = jsonDecode(raw) as List<dynamic>;
    return list.map((e) => WishModel.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<void> saveWishes(List<WishModel> wishes) async {
    final raw = jsonEncode(wishes.map((e) => e.toJson()).toList());
    await _write((prefs) => prefs.setString(_key, raw));
  }

  Future<List<String>> loadCategories() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_categoriesKey);
    return raw ?? defaultCategories;
  }

  Future<void> saveCategories(List<String> categories) async {
    await _write((prefs) => prefs.setStringList(_categoriesKey, categories));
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
