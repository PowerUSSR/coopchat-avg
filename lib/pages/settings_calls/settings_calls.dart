// АлХиТех: «Настройки → Звонки». Помогает включить разрешения, без которых
// входящий звонок не будит заблокированный телефон (макет «Входящий звонок», экран 5).

import 'dart:convert';

import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/utils/auto_start_guide.dart';
import 'package:fluffychat/utils/device_report.dart';
import 'package:fluffychat/utils/phone_setup.dart';
import 'package:fluffychat/utils/platform_infos.dart';
import 'package:fluffychat/widgets/matrix.dart';
import 'package:fluffychat/widgets/phone_setup_dialog.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:uuid/uuid.dart';

class SettingsCalls extends StatefulWidget {
  const SettingsCalls({super.key});

  @override
  State<SettingsCalls> createState() => _SettingsCallsState();
}

class _SettingsCallsState extends State<SettingsCalls>
    with WidgetsBindingObserver {
  bool? _fullScreen;
  bool? _notifications;
  bool? _battery;
  bool _testScheduled = false;
  Map<String, Object?> _state = const {};
  List<PhoneSetupItem> _problems = const [];

  Future<void> _setupAll() async {
    await showPhoneSetup(context, Matrix.of(context).client, _problems);
    await _refresh();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Человек вернулся из системных настроек — проверяем заново.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    if (!PlatformInfos.isAndroid) return;
    final results = await Future.wait([
      CallSetupStatus.fullScreen(),
      CallSetupStatus.notifications(),
      AndroidSystem.isIgnoringBatteryOptimizations(),
    ]);
    final state = await AndroidSystem.fullState();
    final problems = await PhoneSetup.problems();
    if (!mounted) return;
    setState(() {
      _state = state;
      _problems = problems;
      _fullScreen = results[0];
      _notifications = results[1];
      _battery = results[2];
    });
  }

  /// Почему звонок могут не услышать: беззвучный режим, «Не беспокоить»
  /// или слишком тихая мелодия. null — всё в порядке.
  String? get _soundProblem {
    if (_state['dnd'] == true) {
      return 'Включён режим «Не беспокоить»: звонки приходят без звука.';
    }
    if (_state['ringer'] == 'без звука') {
      return 'Телефон в беззвучном режиме.';
    }
    if (_state['ringer'] == 'вибрация') {
      return 'Телефон только вибрирует, мелодии звонка не будет.';
    }
    final volume = _state['ringVolume'];
    final max = _state['ringVolumeMax'];
    if (volume is int && max is int && max > 0 && volume * 3 <= max) {
      return 'Громкость звонка $volume из $max — из кармана можно не услышать.';
    }
    return null;
  }

  Future<void> _testCall() async {
    setState(() => _testScheduled = true);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Через 10 секунд придёт тестовый звонок. Заблокируйте телефон.',
        ),
      ),
    );
    await Future.delayed(const Duration(seconds: 10));
    await FlutterCallkitIncoming.showCallkitIncoming(
      CallKitParams(
        id: const Uuid().v4(),
        nameCaller: 'Тестовый звонок',
        appName: AppSettings.applicationName.value,
        handle: 'Аудиозвонок · АлХиТех Чат',
        type: 0,
        duration: 30000,
        extra: {
          'alchetechTest': true,
          'at': DateTime.now().millisecondsSinceEpoch.toString(),
        },
        missedCallNotification: const NotificationParams(
          showNotification: false,
        ),
        android: const AndroidParams(
          isShowFullLockedScreen: true,
          isImportant: true,
          isShowLogo: false,
          backgroundColor: '#10301C',
          textColor: '#FFFFFF',
          actionColor: '#1F7A38',
          textAccept: 'Принять',
          textDecline: 'Отклонить',
          ringtonePath: 'system_ringtone_default',
          incomingCallNotificationChannelName: 'Входящий звонок',
          missedCallNotificationChannelName: 'Пропущенный звонок',
        ),
      ),
    );
    if (mounted) setState(() => _testScheduled = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Звонки')),
      body: !PlatformInfos.isAndroid
          ? ListView(
              padding: const EdgeInsets.all(16),
              children: const [_ReportSection()],
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Чтобы звонок будил телефон',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'Включите три разрешения. Это нужно один раз — дальше '
                        'звонки будут показываться на весь экран, даже на '
                        'заблокированном телефоне.',
                      ),
                    ],
                  ),
                ),
                if (_problems.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _setupAll,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                    ),
                    icon: const Icon(Icons.phonelink_setup_outlined),
                    label: const Text('Включить всё одной кнопкой'),
                  ),
                ],
                const SizedBox(height: 12),
                _PermissionTile(
                  ok: _fullScreen,
                  title: 'Звонок на весь экран',
                  text: 'Показывать входящий звонок поверх экрана блокировки',
                  onEnable: FlutterCallkitIncoming.requestFullIntentPermission,
                ),
                _PermissionTile(
                  ok: _notifications,
                  title: 'Уведомления о звонках',
                  text: 'Всплывающие, со звуком',
                  onEnable: AndroidSystem.openNotificationSettings,
                ),
                _PermissionTile(
                  ok: _battery,
                  title: 'Работа в фоне',
                  text: 'Без ограничений батареи, чтобы Android не «усыплял» чат',
                  onEnable: AndroidSystem.requestIgnoreBatteryOptimizations,
                ),
                if (AutoStartGuide.forVendor(_state['vendor']) case final guide?)
                  _HintCard(
                    title: guide.title,
                    text: guide.text,
                    button: 'Открыть настройки',
                    onPressed: AndroidSystem.openAutoStart,
                    secondButton: guide.extraButton,
                    onSecondPressed: AndroidSystem.openAppPermissions,
                  ),
                if (_soundProblem case final problem?)
                  _HintCard(
                    title: 'Звонок может быть не слышен',
                    text: problem,
                    button: 'Настройки звука',
                    onPressed: AndroidSystem.openSoundSettings,
                  ),
                if (_state['saver'] == true)
                  const _HintCard(
                    title: 'Включено энергосбережение',
                    text:
                        'В этом режиме Android задерживает уведомления. Если '
                        'ждёте важный звонок, выключите его в шторке сверху.',
                  ),
                if (_state['vendor'] == 'samsung')
                  const _HintCard(
                    title: 'Samsung',
                    text:
                        'Настройки → Уведомления → Стиль всплывающих '
                        'уведомлений → «Подробно». Иначе плашка сверху может '
                        'не показываться.',
                  ),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _testScheduled ? null : _testCall,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                  ),
                  child: const Text('Проверить: тестовый звонок через 10 секунд'),
                ),
                const SizedBox(height: 8),
                Text(
                  'Нажмите, заблокируйте телефон и подождите — экран должен '
                  'включиться сам.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 24),
                const _ReportSection(),
              ],
            ),
    );
  }
}

/// Жёлтая подсказка с кнопкой, которая сразу открывает нужный экран.
class _HintCard extends StatelessWidget {
  final String title;
  final String text;
  final String? button;
  final Future<void> Function()? onPressed;
  final String? secondButton;
  final Future<void> Function()? onSecondPressed;

  const _HintCard({
    required this.title,
    required this.text,
    this.button,
    this.onPressed,
    this.secondButton,
    this.onSecondPressed,
  });

  @override
  Widget build(BuildContext context) {
    const color = Color(0xFF5C3B00);
    final button = this.button;
    final secondButton = this.secondButton;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF4DE),
        border: Border.all(color: const Color(0xFFF0D9A8)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w500, color: color),
          ),
          const SizedBox(height: 4),
          Text(text, style: const TextStyle(color: color)),
          if (button != null) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: () => onPressed?.call(),
                  child: Text(button),
                ),
                if (secondButton != null)
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(foregroundColor: color),
                    onPressed: () => onSecondPressed?.call(),
                    child: Text(secondButton),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _PermissionTile extends StatelessWidget {
  final bool? ok;
  final String title;
  final String text;
  final Future<void> Function() onEnable;

  const _PermissionTile({
    required this.ok,
    required this.title,
    required this.text,
    required this.onEnable,
  });

  @override
  Widget build(BuildContext context) {
    final ok = this.ok;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            CircleAvatar(
              radius: 16,
              backgroundColor: ok == null
                  ? Colors.grey
                  : ok
                  ? const Color(0xFF1F7A38)
                  : const Color(0xFFC0392B),
              foregroundColor: Colors.white,
              child: Icon(
                ok == true ? Icons.check : Icons.priority_high,
                size: 18,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                  Text(
                    ok == true ? '$text — включено' : text,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            if (ok == false) ...[
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => onEnable(),
                child: const Text('Включить'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Технический отчёт: посмотреть и отправить администратору.
class _ReportSection extends StatefulWidget {
  const _ReportSection();

  @override
  State<_ReportSection> createState() => _ReportSectionState();
}

class _ReportSectionState extends State<_ReportSection> {
  bool _busy = false;
  bool _auto = true;

  @override
  void initState() {
    super.initState();
    DeviceReport.isAutoEnabled().then((on) {
      if (mounted) setState(() => _auto = on);
    });
  }

  Future<void> _setAuto(bool on) async {
    setState(() => _auto = on);
    await DeviceReport.setAutoEnabled(on);
  }

  Future<void> _show() async {
    final client = Matrix.of(context).client;
    setState(() => _busy = true);
    final report = await DeviceReport.collect(client);
    if (!mounted) return;
    setState(() => _busy = false);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Что отправляется'),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: SelectableText(
              const JsonEncoder.withIndent('  ').convert(report),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Закрыть'),
          ),
        ],
      ),
    );
  }

  Future<void> _send() async {
    final client = Matrix.of(context).client;
    setState(() => _busy = true);
    final ok = await DeviceReport.send(client, reason: 'manual');
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Отчёт отправлен администратору.'
              : 'Не удалось отправить отчёт. Проверьте интернет.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _auto,
              onChanged: _setAuto,
              title: const Text('Отправлять технический отчёт'),
              subtitle: const Text(
                'Модель и состояние телефона, версия приложения, разрешения, '
                'журнал последних звонков и уведомлений: когда были, сколько '
                'шли, дошли ли, были ли ошибки. Помогает администратору '
                'настроить чат под ваш телефон. Переписка, контакты, '
                'длительность разговоров и местоположение не отправляются.',
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _busy ? null : _show,
                    child: const Text('Что отправляется'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    onPressed: _busy ? null : _send,
                    child: const Text('Отправить сейчас'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Проверки разрешений для звонков — нужны и странице, и подсказке при запуске.
abstract class CallSetupStatus {
  static Future<bool> fullScreen() async {
    try {
      return await FlutterCallkitIncoming.canUseFullScreenIntent();
    } catch (e) {
      Logs().w('canUseFullScreenIntent failed', e);
      return true;
    }
  }

  static Future<bool> notifications() async {
    try {
      return await FlutterLocalNotificationsPlugin()
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.areNotificationsEnabled() ??
          true;
    } catch (e) {
      Logs().w('areNotificationsEnabled failed', e);
      return true;
    }
  }

  static Future<bool> allOk() async {
    if (!PlatformInfos.isAndroid) return true;
    final r = await Future.wait([
      fullScreen(),
      notifications(),
      AndroidSystem.isIgnoringBatteryOptimizations(),
    ]);
    return r.every((ok) => ok);
  }
}
