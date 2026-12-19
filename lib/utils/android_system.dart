// АлХиТех: доступ к системным настройкам Android, нужным для звонков.
// На других платформах все методы ничего не делают.

import 'package:fluffychat/utils/platform_infos.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';

abstract class AndroidSystem {
  static const _channel = MethodChannel('ru.alchetech/system');

  /// Показывать окно приложения поверх экрана блокировки (только во время
  /// звонка, чтобы чаты не были видны без разблокировки).
  static Future<void> setShowWhenLocked(bool on) async {
    if (!PlatformInfos.isAndroid) return;
    try {
      await _channel.invokeMethod('setShowWhenLocked', on);
    } catch (e) {
      Logs().w('setShowWhenLocked failed', e);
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
