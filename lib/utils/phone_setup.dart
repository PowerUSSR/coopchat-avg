// АлХиТех: что на телефоне мешает звонкам, уведомлениям и обновлениям и как
// это исправить. Список один на всех: по нему работают и окно «Настроить
// телефон», и подсказка при запуске.
//
// Android не даёт программе самой выдать себе разрешение: на каждое он
// показывает своё окно «Разрешить?». Поэтому мы показываем эти окна по
// очереди, а человек только соглашается. Громкость звонка включаем сами.

import 'package:fluffychat/pages/settings_calls/settings_calls.dart';
import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/utils/auto_start_guide.dart';
import 'package:fluffychat/utils/call_log.dart';
import 'package:fluffychat/utils/platform_infos.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum PhoneSetupId {
  notifications,
  microphone,
  battery,
  store,
  sound,
  fullScreen,
  autoStart,
}

class PhoneSetupItem {
  final PhoneSetupId id;
  final String title;
  final String text;

  /// Показывает системное окно, открывает настройки или исправляет сразу.
  final Future<void> Function() fix;

  /// Если [fix] не помог (например, Android больше не показывает окно после
  /// двух отказов) — открыть настройки, где это включается руками.
  final Future<void> Function()? fallback;

  /// Здесь одним согласием не обойтись: перед открытием настроек объясняем,
  /// какой переключатель включить.
  final String? instruction;

  const PhoneSetupItem({
    required this.id,
    required this.title,
    required this.text,
    required this.fix,
    this.fallback,
    this.instruction,
  });
}

abstract class PhoneSetup {
  static const _askedKey = 'ru.alchetech.setup.asked';
  static const _askedAtKey = 'ru.alchetech.setup.asked_at';
  static const _soundAskedKey = 'ru.alchetech.setup.sound_asked';
  static const _autoStartDoneKey = 'ru.alchetech.setup.autostart_done';

  /// Что сейчас не настроено. Пустой список — всё в порядке.
  static Future<List<PhoneSetupItem>> problems() async {
    if (!PlatformInfos.isAndroid) return const [];
    final state = await AndroidSystem.fullState();
    final prefs = await SharedPreferences.getInstance();
    final guide = AutoStartGuide.forVendor(state['vendor']);
    return [
      if (!await CallSetupStatus.notifications())
        PhoneSetupItem(
          id: PhoneSetupId.notifications,
          title: 'Уведомления',
          text: 'Чтобы видеть сообщения и звонки',
          fix: AndroidSystem.requestNotifications,
          fallback: AndroidSystem.openNotificationSettings,
        ),
      if (state['microphone'] == false)
        PhoneSetupItem(
          id: PhoneSetupId.microphone,
          title: 'Микрофон',
          text: 'Чтобы вас слышали в звонках',
          fix: AndroidSystem.requestMicrophone,
          fallback: AndroidSystem.openAppPermissions,
        ),
      if (!await AndroidSystem.isIgnoringBatteryOptimizations())
        PhoneSetupItem(
          id: PhoneSetupId.battery,
          title: 'Работа чата в фоне',
          text: 'Чтобы звонки приходили при выключенном экране',
          fix: AndroidSystem.requestIgnoreBatteryOptimizations,
        ),
      if (state['storeBackground'] == false)
        PhoneSetupItem(
          id: PhoneSetupId.store,
          title: 'Работа магазина в фоне',
          text: 'Чтобы новые версии ставились сами',
          fix: AndroidSystem.requestStoreBackground,
        ),
      if (_soundIsBad(state))
        PhoneSetupItem(
          id: PhoneSetupId.sound,
          title: 'Звук звонка',
          text: _soundText(state),
          fix: AndroidSystem.fixRinger,
          fallback: AndroidSystem.openSoundSettings,
        ),
      if (!await CallSetupStatus.fullScreen())
        PhoneSetupItem(
          id: PhoneSetupId.fullScreen,
          title: 'Звонок на весь экран',
          text: 'Чтобы звонок был виден на заблокированном телефоне',
          fix: FlutterCallkitIncoming.requestFullIntentPermission,
          instruction:
              'На следующем экране включите переключатель для «АлХиТех Чат» и '
              'вернитесь назад.',
        ),
      if (guide != null && await _autoStartNeeded(guide, state, prefs))
        PhoneSetupItem(
          id: PhoneSetupId.autoStart,
          title: 'Автозапуск',
          text: 'Чтобы телефон не закрывал чат в фоне',
          fix: AndroidSystem.openAutoStart,
          instruction: '${guide.text} Потом вернитесь назад.',
        ),
    ];
  }

  static bool _soundIsBad(Map<String, Object?> state) {
    if (state['ringer'] == 'без звука' || state['ringer'] == 'вибрация') {
      return true;
    }
    final volume = state['ringVolume'];
    final max = state['ringVolumeMax'];
    return volume is int && max is int && max > 0 && volume * 3 <= max;
  }

  static String _soundText(Map<String, Object?> state) =>
      switch (state['ringer']) {
        'без звука' => 'Сейчас телефон без звука. Включим мелодию',
        'вибрация' => 'Сейчас только вибрация. Включим мелодию',
        _ =>
          'Сейчас ${state['ringVolume']} из ${state['ringVolumeMax']}. '
              'Сделаем громче',
      };

  /// Включён ли автозапуск, Android не сообщает (кроме Xiaomi). Поэтому верим
  /// человеку, а если уведомления всё равно опаздывают — просим ещё раз.
  static Future<bool> _autoStartNeeded(
    AutoStartGuide guide,
    Map<String, Object?> state,
    SharedPreferences prefs,
  ) async {
    if (state['vendor'] == 'xiaomi' && state['miuiAutoStart'] is bool) {
      return state['miuiAutoStart'] == false ||
          state['miuiLockScreen'] == false ||
          state['miuiBackgroundWindow'] == false;
    }
    final doneAt = prefs.getInt(_autoStartDoneKey);
    if (doneAt == null && guide.strict) return true;
    return await PushLog.lateCount(sinceSec: doneAt) >= 3;
  }

  static Future<void> markAutoStartDone() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_autoStartDoneKey, _now());
  }

  /// Пора ли самим предложить настройку. Отказались — напомним через три дня,
  /// потом раз в неделю, всего не больше пяти раз. Из-за одного только звука
  /// беспокоим единственный раз: вибрацию могли включить нарочно.
  static Future<bool> shouldOffer(List<PhoneSetupItem> problems) async {
    if (problems.isEmpty) return false;
    final prefs = await SharedPreferences.getInstance();
    if (problems.every((p) => p.id == PhoneSetupId.sound)) {
      return prefs.getBool(_soundAskedKey) != true;
    }
    final asked = prefs.getInt(_askedKey) ?? 0;
    if (asked == 0) return true;
    if (asked >= 5) return false;
    final pause = asked == 1
        ? const Duration(days: 3)
        : const Duration(days: 7);
    return _now() - (prefs.getInt(_askedAtKey) ?? 0) > pause.inSeconds;
  }

  static Future<void> markOffered(List<PhoneSetupItem> problems) async {
    final prefs = await SharedPreferences.getInstance();
    if (problems.any((p) => p.id == PhoneSetupId.sound)) {
      await prefs.setBool(_soundAskedKey, true);
    }
    if (problems.every((p) => p.id == PhoneSetupId.sound)) return;
    await prefs.setInt(_askedKey, (prefs.getInt(_askedKey) ?? 0) + 1);
    await prefs.setInt(_askedAtKey, _now());
  }

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
}
