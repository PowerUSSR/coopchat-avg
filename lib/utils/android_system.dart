// АлХиТех: доступ к системным настройкам Android, нужным для звонков.
// На других платформах все методы ничего не делают.

import 'package:fluffychat/utils/platform_infos.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';

/// Куда выводится звук разговора.
enum CallAudioRoute { phone, speaker, bluetooth }

abstract class AndroidSystem {
  static const _channel = MethodChannel('ru.alchetech/system');

  /// Состояние телефона. В отличие от [_channel] работает и без открытого
  /// окна чата — когда уведомление пришло в фоне.
  static const _state = MethodChannel('ru.alchetech/state');

  static Future<Map<String, Object?>> _readState(String method) async {
    if (!PlatformInfos.isAndroid) return const {};
    try {
      return await _state
              .invokeMapMethod<String, Object?>(method)
              .timeout(const Duration(seconds: 2)) ??
          const {};
    } catch (e) {
      Logs().w('AndroidSystem.$method failed', e);
      return const {};
    }
  }

  /// Экран, сон, экономия батареи, тип сети.
  static Future<Map<String, Object?>> briefState() => _readState('brief');

  /// То же и ещё: громкость звонка, «Не беспокоить», ограничения фона,
  /// марка телефона, почему Android закрывал чат.
  static Future<Map<String, Object?>> fullState() => _readState('full');

  static Future<void> _open(String method) async {
    if (!PlatformInfos.isAndroid) return;
    try {
      await _state.invokeMethod(method);
    } catch (e) {
      Logs().w('AndroidSystem.$method failed', e);
    }
  }

  /// Закрыть экран входящего звонка: звонящий положил трубку.
  static Future<void> closeCallScreen() => _open('closeCallScreen');

  /// Системный экран «Автозапуск» (у каждой марки свой).
  static Future<void> openAutoStart() => _open('openAutoStart');

  /// Xiaomi: «Другие разрешения»; у остальных — страница чата в настройках.
  static Future<void> openAppPermissions() => _open('openAppPermissions');

  /// Системное окно «Разрешить магазину работать в фоне?». Без этого Android
  /// проверяет обновления раз в 4–20 часов вместо часа.
  static Future<void> requestStoreBackground() =>
      _open('requestStoreBackground');

  /// Включить мелодию звонка и сделать её громче. Если телефон не дал,
  /// ничего не меняется — тогда открываем настройки звука.
  static Future<void> fixRinger() => _open('fixRinger');

  /// Системное окно «Разрешить доступ к микрофону?».
  static Future<void> requestMicrophone() => _request('microphone');

  /// Системное окно «Разрешить уведомления?» (Android 13 и новее).
  static Future<void> requestNotifications() => _request('notifications');

  static Future<void> _request(String permission) async {
    if (!PlatformInfos.isAndroid) return;
    try {
      await _channel.invokeMethod('requestPermission', permission);
    } catch (e) {
      Logs().w('Unable to request $permission', e);
    }
  }

  static Future<void> openSoundSettings() => _open('openSoundSettings');

  /// Состояние экрана блокировки для слоя звонка:
  ///   true  — окно чата поверх блокировки, телефон заблокирован;
  ///   false — телефон разблокирован, всё как обычно;
  ///   null  — ещё неизвестно. Пока неизвестно, переписки СКРЫТЫ:
  ///           при любом сомнении закрываем, а не показываем.
  /// На Android начинаем с «неизвестно», пока система не ответит.
  static final ValueNotifier<bool?> overLock = ValueNotifier(
    PlatformInfos.isAndroid ? null : false,
  );
  static bool _listening = false;
  static bool _callActive = false;

  static Future<void> _queryLock() async {
    try {
      overLock.value = await _channel.invokeMethod<bool>('overLock') == true;
    } catch (_) {
      overLock.value = false;
    }
  }

  static void listenLockState() {
    if (_listening || !PlatformInfos.isAndroid) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'overLock') overLock.value = call.arguments == true;
      return null;
    });
    WidgetsBinding.instance.addObserver(_LockLifecycle());
    _queryLock();
  }

  /// Показывать окно приложения поверх экрана блокировки (только во время
  /// звонка, чтобы чаты не были видны без разблокировки).
  static Future<void> setShowWhenLocked(bool on) async {
    if (!PlatformInfos.isAndroid) return;
    _callActive = on;
    try {
      await _channel.invokeMethod('setShowWhenLocked', on);
    } catch (e) {
      Logs().w('setShowWhenLocked failed', e);
    }
  }

  /// Датчик приближения: во время разговора экран гаснет у уха.
  /// Возвращает true, если система действительно включила датчик.
  static Future<bool> setProximity(bool on) async {
    if (!PlatformInfos.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('setProximity', on) ?? false;
    } catch (e) {
      Logs().w('setProximity failed', e);
      return false;
    }
  }

  /// Громкая связь напрямую через Android.
  /// Возвращает true, если Android подтвердил переключение,
  /// false — если отказал, null — если это не Android.
  /// [callId] — номер звонка в системной службе вызовов: пока звонок в ней
  /// зарегистрирован, звуком управляет она.
  static Future<bool?> setSpeaker(bool on, {String? callId}) async {
    if (!PlatformInfos.isAndroid) return null;
    try {
      return await _channel.invokeMethod<bool>('setSpeaker', {
        'on': on,
        'callId': callId,
      });
    } catch (e) {
      Logs().w('setSpeaker failed', e);
      return false;
    }
  }

  /// Перевести разговор на Bluetooth (машина, гарнитура) или на сам телефон.
  /// Для громкой связи — [setSpeaker].
  static Future<bool> setAudioRoute(CallAudioRoute route, {String? callId}) async {
    if (!PlatformInfos.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('setAudioRoute', {
            'route': route.name,
            'callId': callId,
          }) ??
          false;
    } catch (e) {
      Logs().w('setAudioRoute failed', e);
      return false;
    }
  }

  /// Куда сейчас идёт звук разговора и подключён ли Bluetooth.
  /// [onlyWatch] — из Bluetooth подключены только часы, говорить через них
  /// не нужно.
  static Future<({CallAudioRoute route, bool bluetooth, bool onlyWatch})?>
  audioRoutes({String? callId}) async {
    if (!PlatformInfos.isAndroid) return null;
    try {
      final map = await _channel.invokeMapMethod<String, Object?>(
        'audioRoutes',
        callId,
      );
      if (map == null) return null;
      return (
        route: CallAudioRoute.values.firstWhere(
          (r) => r.name == map['route'],
          orElse: () => CallAudioRoute.phone,
        ),
        bluetooth: map['bluetooth'] == true,
        onlyWatch: map['onlyWatch'] == true,
      );
    } catch (e) {
      Logs().w('audioRoutes failed', e);
      return null;
    }
  }

  /// Снимок звуковой системы: режим, куда идёт звук, громкости.
  static Future<Map<String, Object?>> audioState({String? callId}) async {
    if (!PlatformInfos.isAndroid) return const {};
    try {
      return await _channel.invokeMapMethod<String, Object?>(
            'audioState',
            callId,
          ) ??
          const {};
    } catch (e) {
      Logs().w('audioState failed', e);
      return const {};
    }
  }

  /// Уход со звонка к перепискам: на заблокированном телефоне окно чата
  /// пропадает с экрана блокировки, и Android просит пароль.
  static Future<void> leaveLockScreen() async {
    if (!PlatformInfos.isAndroid) return;
    try {
      await _channel.invokeMethod('leaveLockScreen');
    } catch (e) {
      Logs().w('leaveLockScreen failed', e);
    }
  }

  static Future<bool> isIgnoringBatteryOptimizations() async {
    if (!PlatformInfos.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          true;
    } catch (e) {
      Logs().w('isIgnoringBatteryOptimizations failed', e);
      return true;
    }
  }

  static Future<void> requestIgnoreBatteryOptimizations() async {
    if (!PlatformInfos.isAndroid) return;
    try {
      await _channel.invokeMethod('requestIgnoreBatteryOptimizations');
    } catch (e) {
      Logs().w('requestIgnoreBatteryOptimizations failed', e);
    }
  }

  /// Магазин программ компании «АлХиТех Приложения».
  static const String storePackage = 'ru.alchetech.store';

  static Future<bool> isPackageInstalled(String package) async {
    if (!PlatformInfos.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isPackageInstalled', package) ??
          false;
    } catch (e) {
      Logs().w('isPackageInstalled failed', e);
      return false;
    }
  }

  static Future<bool> launchPackage(String package) async {
    if (!PlatformInfos.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('launchPackage', package) ??
          false;
    } catch (e) {
      Logs().w('launchPackage failed', e);
      return false;
    }
  }

  static Future<void> openNotificationSettings() async {
    if (!PlatformInfos.isAndroid) return;
    try {
      await _channel.invokeMethod('openNotificationSettings');
    } catch (e) {
      Logs().w('openNotificationSettings failed', e);
    }
  }
}

/// Во время звонка: как только окно теряет фокус или уходит с экрана
/// (погас экран, шторка, другое окно) — переписки сразу скрываются, ещё до
/// того как экран погаснет. Обратно открываются только после ответа системы,
/// что телефон разблокирован.
class _LockLifecycle with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      AndroidSystem._queryLock();
    } else if (AndroidSystem._callActive) {
      AndroidSystem.overLock.value = null;
    }
  }
}
