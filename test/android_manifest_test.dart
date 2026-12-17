import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _kotlinDir = 'android/app/src/main/kotlin/com/ufomiao/love_time';

void main() {
  late String manifest;

  setUpAll(() {
    // 去掉注释，避免注释中的文字让断言误通过。
    manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync()
        .replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');
  });

  Matcher declaresPermission(String name) =>
      contains('<uses-permission android:name="android.permission.$name"');

  test('declares receivers required for scheduled Android notifications', () {
    expect(
      manifest,
      contains('com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver'),
    );
    expect(
      manifest,
      contains('com.dexterous.flutterlocalnotifications.ScheduledNotificationBootReceiver'),
    );
    expect(manifest, contains('android.intent.action.BOOT_COMPLETED'));
    expect(manifest, contains('android.intent.action.MY_PACKAGE_REPLACED'));
    expect(manifest, contains('android.intent.action.QUICKBOOT_POWERON'));
    expect(manifest, contains('com.htc.intent.action.QUICKBOOT_POWERON'));
  });

  test('does not request exact alarms', () {
    expect(manifest, isNot(contains('EXACT_ALARM')));
  });

  test('declares permissions for the companion service', () {
    for (final permission in [
      'POST_NOTIFICATIONS',
      'PACKAGE_USAGE_STATS',
      'FOREGROUND_SERVICE',
      'FOREGROUND_SERVICE_SPECIAL_USE',
      'FOREGROUND_SERVICE_LOCATION',
      'ACCESS_COARSE_LOCATION',
      'ACCESS_FINE_LOCATION',
    ]) {
      expect(manifest, declaresPermission(permission));
    }
  });

  test('declares a private companion service with location and specialUse types', () {
    final service = RegExp(
      r'<service\s[^>]*android:name="\.CompanionForegroundService".*?</service>',
      dotAll: true,
    ).stringMatch(manifest);

    expect(service, isNotNull);
    expect(service, contains('android:exported="false"'));
    expect(service, contains('android:foregroundServiceType="location|specialUse"'));
    expect(service, contains('android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE'));
  });

  test('declares the home screen widget receiver and its metadata', () {
    final receiver = RegExp(
      r'<receiver\s[^>]*android:name="\.CompanionWidgetProvider".*?</receiver>',
      dotAll: true,
    ).stringMatch(manifest);

    expect(receiver, isNotNull);
    expect(receiver, contains('android:exported="false"'));
    for (final action in [
      'android.appwidget.action.APPWIDGET_UPDATE',
      'android.intent.action.TIME_SET',
      'android.intent.action.TIMEZONE_CHANGED',
    ]) {
      expect(receiver, contains(action));
    }
    expect(receiver, contains('android:name="android.appwidget.provider"'));
    expect(receiver, contains('android:resource="@xml/companion_widget_info"'));

    final info = File('android/app/src/main/res/xml/companion_widget_info.xml')
        .readAsStringSync();
    expect(info, contains('android:initialLayout="@layout/companion_widget"'));
    expect(info, contains('android:targetCellWidth="4"'));
    expect(info, contains('android:targetCellHeight="2"'));
    expect(info, contains('android:minWidth="250dp"'));
    expect(info, contains('android:minHeight="110dp"'));
  });

  test('pairs day and night widget colors', () {
    Set<String> colors(String dir) =>
        RegExp(r'<color name="(\w+)"')
            .allMatches(File('android/app/src/main/res/$dir/companion_widget.xml')
                .readAsStringSync())
            .map((match) => match.group(1)!)
            .toSet();

    expect(colors('values'), isNotEmpty);
    expect(colors('values-night'), colors('values'));
  });

  test('exposes the widget method channel contract', () {
    final source =
        File('$_kotlinDir/CompanionWidgetProvider.kt').readAsStringSync();

    expect(source, contains('"com.ufomiao.love_time/widget"'));
    for (final method in ['update', 'clearPartner', 'consumeOpenNow']) {
      expect(source, contains('"$method" ->'), reason: '缺少接口 $method');
    }
    expect(source, contains('"onOpenNow"'));
  });

  test('declares package visibility without QUERY_ALL_PACKAGES', () {
    final queries =
        RegExp(r'<queries>.*?</queries>', dotAll: true).stringMatch(manifest);

    expect(queries, contains('android.intent.category.LAUNCHER'));
    expect(queries, contains('android.intent.category.HOME'));
    expect(queries, contains('android.view.InputMethod'));
    expect(manifest, isNot(contains('QUERY_ALL_PACKAGES')));
  });

  test('keeps notification plugin classes in release builds', () {
    final rules = File('android/app/proguard-rules.pro').readAsStringSync();
    expect(rules, contains('-keep class com.dexterous.** { *; }'));
  });

  test('exposes the presence method channel contract', () {
    final source = File('$_kotlinDir/MainActivity.kt').readAsStringSync();

    expect(source, contains('"com.ufomiao.love_time/presence"'));
    for (final method in [
      'getDevicePresence',
      'getForegroundApp',
      'checkPermissions',
      'openPermissionSettings',
      'startCompanion',
      'stopCompanion',
      'updateCompanion',
      'setCompanionMode',
      'pauseCompanion',
      'resumeCompanion',
      'getCompanionState',
    ]) {
      expect(source, contains('"$method" ->'), reason: '缺少接口 $method');
    }
  });
}
