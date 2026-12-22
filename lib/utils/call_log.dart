// АлХиТех: журнал последних звонков и уведомлений для технического отчёта.
//
// Нужен, чтобы видеть факты: сколько секунд уведомление шло до телефона,
// зазвонил ли он, сколько соединялся звонок и были ли обрывы.
// Чего здесь НЕТ: имён, номеров, текста сообщений и длительности разговоров.
//
// Хранится на телефоне: последние 20 звонков и 40 уведомлений.

import 'dart:async';
import 'dart:convert';

import 'package:fluffychat/utils/android_system.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

int _nowSec() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

Future<List<Map<String, Object?>>> _load(String key) async {
  final prefs = await SharedPreferences.getInstance();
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

Future<void> _save(
  String key,
  List<Map<String, Object?>> list,
  int max,
) async {
  final prefs = await SharedPreferences.getInstance();
  final from = list.length > max ? list.length - max : 0;
  await prefs.setString(key, jsonEncode(list.sublist(from)));
}

/// Последние уведомления: сколько шли и как обработаны.
abstract class PushLog {
  static const _key = 'ru.alchetech.log.push';
  static const _max = 40;
  static Future<void> _queue = Future.value();

  /// [kind] — «call», «msg» или «clear» (служебное, обнуляет счётчик).
  /// [sentAt] — когда сервер получил событие, [took] — обработка на телефоне.
  static Future<void> add({
    required String kind,
    required DateTime receivedAt,
    required Duration took,
    DateTime? sentAt,
    String? error,
    int retries = 0,
    Map<String, Object?> state = const {},
  }) => _queue = _queue.then((_) async {
    try {
      final list = await _load(_key);
      list.add({
        't': receivedAt.millisecondsSinceEpoch ~/ 1000,
        'k': kind,
        if (sentAt != null)
          'd': receivedAt.difference(sentAt).inMilliseconds / 1000,
        'ms': took.inMilliseconds,
        if (retries > 0) 'retry': retries,
        'err': ?error,
        ...state,
      });
      await _save(_key, list, _max);
    } catch (e) {
      Logs().w('PushLog.add failed', e);
    }
  });

  static Future<List<Map<String, Object?>>> entries() => _load(_key);

  /// Сколько уведомлений за последние 7 дней опоздали больше чем на минуту.
  /// Если часы телефона сбиты, все задержки сдвинуты одинаково — поэтому
  /// считаем от самой маленькой.
  static Future<int> lateCount({int? sinceSec}) async {
    final weekAgo = _nowSec() - 7 * 24 * 3600;
    final from = sinceSec != null && sinceSec > weekAgo ? sinceSec : weekAgo;
    final delays = [
      for (final e in await entries())
        if ((e['t'] as num? ?? 0) >= from && e['d'] is num) e['d'] as num,
    ];
    if (delays.isEmpty) return 0;
    final base = delays.reduce((a, b) => a < b ? a : b);
    return delays.where((d) => d - base > 60).length;
  }
}

/// Последние звонки.
abstract class CallLog {
  static const _key = 'ru.alchetech.log.calls';
  static const _roomsKey = 'ru.alchetech.log.call_rooms';
  static const _max = 20;
  static Future<void> _queue = Future.value();

  /// Номер события «звонок», которое мы отправили последним: по нему сервер
  /// сверяет, дошёл ли звонок до телефона собеседника.
  static String? lastSentRingId;

  /// Звонки, которые завершили мы сами (звонящий положил трубку, ответили на
  /// другом устройстве). Плагин сообщает о них как об «отклонённых» — без
  /// этой отметки звонящему ушёл бы ложный отказ.
  static final Set<String> endedByApp = {};

  /// Сколько открытых экранов слушают кнопки звонка. Если ни одного (чат был
  /// закрыт), об отказе сообщает фоновая часть.
  static int listeners = 0;

  static Future<void> _update(
    void Function(List<Map<String, Object?>> list) change,
  ) => _queue = _queue.then((_) async {
    try {
      final list = await _load(_key);
      change(list);
      await _save(_key, list, _max);
    } catch (e) {
      Logs().w('CallLog update failed', e);
    }
  });

  /// Начать запись. Возвращает её номер.
  static String start(Map<String, Object?> data) {
    final id = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    _update((list) => list.add({'id': id, 't': _nowSec(), ...data}));
    return id;
  }

  /// Входящий звонок, на который ответили: продолжаем ту же запись, что
  /// началась с уведомления. Если её нет (ответили в открытом чате) — новая.
  static Future<String> answer(
    String roomId,
    Map<String, Object?> data,
  ) async {
    String? id;
    await _update((list) {
      final from = _nowSec() - 180;
      for (final e in list.reversed) {
        if (e['dir'] == 'in' &&
            e['room'] == roomId &&
            (e['t'] as num? ?? 0) >= from) {
          id = e['id'] as String?;
          e.addAll(data);
          return;
        }
      }
    });
    return id ?? start({'dir': 'in', 'room': roomId, ...data});
  }

  static Future<void> set(String? id, Map<String, Object?> data) async {
    if (id == null) return;
    await _update((list) {
      for (final e in list) {
        if (e['id'] == id) e.addAll(data);
      }
    });
  }

  static Future<List<Map<String, Object?>>> entries() async => [
    for (final e in await _load(_key)) {...e}..remove('room'),
  ];

  /// Тип сети в начале звонка.
  static Future<void> setNetwork(String id) async {
    final state = await AndroidSystem.briefState();
    if (state['net'] != null) await set(id, {'net': state['net']});
  }

  /// Чей был звонок с этим номером — для кнопки «Перезвонить» в уведомлении
  /// о пропущенном: плагин возвращает только номер.
  static Future<void> rememberRoom(String callId, Room room) async {
    try {
      final list = await _load(_roomsKey);
      list.add({
        'call': callId,
        'room': room.id,
        'client': room.client.clientName,
      });
      await _save(_roomsKey, list, 20);
    } catch (e) {
      Logs().w('CallLog.rememberRoom failed', e);
    }
  }

  static Future<({String roomId, String clientName})?> roomOf(
    String callId,
  ) async {
    for (final e in (await _load(_roomsKey)).reversed) {
      if (e['call'] != callId) continue;
      return (
        roomId: e['room'] as String,
        clientName: e['client'] as String? ?? '',
      );
    }
    return null;
  }
}
