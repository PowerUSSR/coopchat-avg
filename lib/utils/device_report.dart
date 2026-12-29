// АлХиТех: технический отчёт устройства для настройки звонков и уведомлений.
//
// Что собираем: модель и система телефона/ПК, версия приложения, разрешения
// (уведомления, звонок на весь экран, работа в фоне), каналы уведомлений
// (есть ли звук), зарегистрирован ли пуш на сервере, когда пришёл последний
// пуш и последние ошибки (звонки, пуши), состояние телефона (экономия
// батареи, громкость звонка, тип сети, почему Android закрывал чат),
// журнал последних звонков и уведомлений: сколько шли, зазвонил ли телефон.
// Чего НЕ собираем: текст сообщений, контакты, номер телефона, геолокацию,
// имена собеседников и длительность разговоров.
//
// Отчёт уходит на наш сервер (POST /av/v1/report) при первом запуске новой
// версии, раз в сутки, после ошибки и по кнопке «Отправить отчёт».

import 'dart:convert';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/utils/call_log.dart';
import 'package:fluffychat/utils/platform_infos.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

abstract class DeviceReport {
  static const String _url = 'https://chatcoop.a-vago.ru/av/v1/report';

  static const _errorsKey = 'ru.alchetech.report.errors';
  static const _pushKey = 'ru.alchetech.report.last_push';
  static const _pushCountKey = 'ru.alchetech.report.push_count';
  static const _metricsKey = 'ru.alchetech.report.metrics';
  static const _audioKey = 'ru.alchetech.report.audio';
  static const _sentBuildKey = 'ru.alchetech.report.sent_build';
  static const _lastSentKey = 'ru.alchetech.report.last_sent';
  static const _lastErrorSentKey = 'ru.alchetech.report.last_error_sent';

  static const _autoKey = 'ru.alchetech.report.auto';

  /// Сколько раз просили включить автозапуск.
  static const autoStartAskedKey = 'ru.alchetech.autostart_asked';

  static const int _maxErrors = 15;

  /// Автоматическая отправка отчётов: по умолчанию включена, человек может
  /// выключить её в «Настройки → Звонки и тех. отчёт».
  static Future<bool> isAutoEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoKey) ?? true;
  }

  static Future<void> setAutoEnabled(bool on) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoKey, on);
  }

  static String _now() => DateTime.now().toIso8601String().substring(0, 19);

  /// Вызывается, когда телефон получил пуш (в том числе в фоне).
  static Future<void> markPushReceived({String? kind}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _pushKey,
        jsonEncode({'at': _now(), 'kind': kind ?? 'message'}),
      );
      await prefs.setInt(_pushCountKey, (prefs.getInt(_pushCountKey) ?? 0) + 1);
    } catch (e) {
      Logs().w('DeviceReport.markPushReceived failed', e);
    }
  }

  /// Запоминает ошибку (звонок, пуш…) и при возможности сразу шлёт отчёт.
  static Future<void> logError(
    String area,
    Object error, {
    Client? client,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final list = _readList(prefs, _errorsKey);
      var text = error.toString();
      if (text.length > 400) text = '${text.substring(0, 400)}…';
      list.add({'at': _now(), 'area': area, 'text': text});
      while (list.length > _maxErrors) {
        list.removeAt(0);
      }
      await prefs.setString(_errorsKey, jsonEncode(list));

      // Не чаще раза в 10 минут, чтобы не засыпать сервер при серии ошибок.
      if (client == null) return;
      if (prefs.getBool(_autoKey) == false) return;
      final last = DateTime.tryParse(prefs.getString(_lastErrorSentKey) ?? '');
      if (last != null &&
          DateTime.now().difference(last) < const Duration(minutes: 10)) {
        return;
      }
      await prefs.setString(_lastErrorSentKey, _now());
      await send(client, reason: 'error:$area');
    } catch (e) {
      Logs().w('DeviceReport.logError failed', e);
    }
  }

  /// Запоминает числовую метрику, например время соединения звонка.
  /// АлХиТех: снимок звуковой системы после нажатия «Динамик».
  static Future<void> logAudio(Map<String, Object?> state) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _audioKey,
        jsonEncode({'at': _now(), ...state}),
      );
    } catch (e) {
      Logs().w('DeviceReport.logAudio failed', e);
    }
  }

  static Future<void> logMetric(String name, num value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_metricsKey);
      final map = raw == null
          ? <String, Object?>{}
          : Map<String, Object?>.from(jsonDecode(raw) as Map);
      map[name] = {'value': value, 'at': _now()};
      await prefs.setString(_metricsKey, jsonEncode(map));
    } catch (e) {
      Logs().w('DeviceReport.logMetric failed', e);
    }
  }

  /// Отправляет отчёт при первом запуске новой версии и раз в сутки.
  static Future<void> sendOnStartIfNeeded(Client client) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_autoKey) == false) return;
      final build = (await PackageInfo.fromPlatform()).buildNumber;
      final last = DateTime.tryParse(prefs.getString(_lastSentKey) ?? '');
      final newBuild = prefs.getString(_sentBuildKey) != build;
      final stale =
          last == null ||
          DateTime.now().difference(last) > const Duration(hours: 20);
      if (!newBuild && !stale) return;
      if (await send(client, reason: newBuild ? 'new-version' : 'periodic')) {
        await prefs.setString(_sentBuildKey, build);
      }
    } catch (e) {
      Logs().w('DeviceReport.sendOnStartIfNeeded failed', e);
    }
  }

  /// Собирает отчёт (его же показываем человеку перед отправкой).
  static Future<Map<String, Object?>> collect(Client client) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final info = await PackageInfo.fromPlatform();

    final report = <String, Object?>{
      'user': client.userID,
      'deviceId': client.deviceID,
      'platform': _platform(),
      'device': await _device(),
      'app': {'version': info.version, 'build': info.buildNumber},
    };

    if (PlatformInfos.isAndroid) {
      report['permissions'] = {
        'notifications': await _safe(_notificationsEnabled, true),
        'fullScreen': await _safe(
          FlutterCallkitIncoming.canUseFullScreenIntent,
          true,
        ),
        'battery': await AndroidSystem.isIgnoringBatteryOptimizations(),
      };
      report['notificationChannels'] = await _safe(_channels, const []);
      report['state'] = await AndroidSystem.fullState();
      report['storeInstalled'] = await AndroidSystem.isPackageInstalled(
        AndroidSystem.storePackage,
      );
    }

    try {
      final pushers = await client.getPushers() ?? [];
      report['pushers'] = [
        for (final p in pushers)
          {'app': p.appId, 'device': p.deviceDisplayName, 'kind': p.kind},
      ];
    } catch (e) {
      report['pushers'] = 'error: $e';
    }

    final lastPush = prefs.getString(_pushKey);
    report['lastPush'] = lastPush == null ? null : jsonDecode(lastPush);
    report['pushCount'] = prefs.getInt(_pushCountKey) ?? 0;
    final metrics = prefs.getString(_metricsKey);
    report['metrics'] = metrics == null ? null : jsonDecode(metrics);
    final audio = prefs.getString(_audioKey);
    report['audio'] = audio == null ? null : jsonDecode(audio);
    report['errors'] = _readList(prefs, _errorsKey);
    report['calls'] = await CallLog.entries();
    report['pushes'] = await PushLog.entries();
    report['autoStartAsked'] = prefs.getInt(autoStartAskedKey) ?? 0;
    report['collectedAt'] = _now();
    // По нему сервер видит, насколько сбиты часы телефона: без этого
    // задержку уведомлений не посчитать.
    report['collectedAtMs'] = DateTime.now().millisecondsSinceEpoch;
    return report;
  }

  /// Отправляет отчёт на сервер. true — сервер принял.
  static Future<bool> send(Client client, {required String reason}) async {
    final token = client.accessToken;
    if (token == null) return false;
    try {
      final report = await collect(client);
      report['reason'] = reason;
      final response = await http
          .post(
            Uri.parse(_url),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(report),
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        Logs().w('DeviceReport: server answered ${response.statusCode}');
        return false;
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastSentKey, _now());
      return true;
    } catch (e) {
      Logs().w('DeviceReport.send failed', e);
      return false;
    }
  }

  static String _platform() {
    if (PlatformInfos.isWeb) return 'web';
    if (PlatformInfos.isAndroid) return 'android';
    if (PlatformInfos.isIOS) return 'ios';
    if (PlatformInfos.isWindows) return 'windows';
    if (PlatformInfos.isMacOS) return 'macos';
    if (PlatformInfos.isLinux) return 'linux';
    return 'other';
  }

  static Future<Map<String, Object?>> _device() async {
    try {
      final plugin = DeviceInfoPlugin();
      if (PlatformInfos.isWeb) {
        final w = await plugin.webBrowserInfo;
        return {
          'manufacturer': 'Браузер',
          'model': w.browserName.name,
          'os': w.platform ?? '',
          'userAgent': w.userAgent,
        };
      }
      if (PlatformInfos.isAndroid) {
        final a = await plugin.androidInfo;
        return {
          'manufacturer': a.manufacturer,
          'brand': a.brand,
          'model': a.model,
          'os': 'Android ${a.version.release}',
          'sdk': a.version.sdkInt,
          'rom': a.display,
        };
      }
      if (PlatformInfos.isWindows) {
        final w = await plugin.windowsInfo;
        return {
          'manufacturer': 'ПК',
          'model': w.productName,
          'os': 'Windows ${w.displayVersion}',
          'build': w.buildNumber,
        };
      }
      return {'manufacturer': _platform(), 'model': ''};
    } catch (e) {
      return {'error': e.toString()};
    }
  }

  static Future<bool> _notificationsEnabled() async =>
      await FlutterLocalNotificationsPlugin()
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.areNotificationsEnabled() ??
      true;

  static Future<List<Map<String, Object?>>> _channels() async {
    final channels =
        await FlutterLocalNotificationsPlugin()
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >()
            ?.getNotificationChannels() ??
        [];
    // У каждого чата свой канал уведомлений, и называется он именем
    // собеседника или группы. Этого в отчёте быть не должно: от каналов
    // чатов берём только количество и сколько из них выключено.
    final chats = channels.where((c) => c.id.startsWith('!'));
    return [
      for (final c in channels)
        if (!c.id.startsWith('!'))
          {
            'id': c.id,
            'name': c.name,
            'importance': c.importance.value,
            'sound': c.playSound,
          },
      {
        'id': 'chats',
        'count': chats.length,
        'off': chats.where((c) => c.importance.value == 0).length,
      },
    ];
  }

  static Future<T> _safe<T>(Future<T> Function() f, T fallback) async {
    try {
      return await f();
    } catch (e) {
      Logs().w('DeviceReport check failed', e);
      return fallback;
    }
  }

  static List<Map<String, Object?>> _readList(
    SharedPreferences prefs,
    String key,
  ) {
    final raw = prefs.getString(key);
    if (raw == null) return [];
    try {
      return [
        for (final e in jsonDecode(raw) as List)
          Map<String, Object?>.from(e as Map),
      ];
    } catch (_) {
      return [];
    }
  }
}
