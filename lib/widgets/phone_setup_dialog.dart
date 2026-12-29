// АлХиТех: «Настроить телефон» — список того, что мешает звонкам и
// обновлениям, и две кнопки: «Разрешить всё» и «Не сейчас».

import 'dart:async';

import 'package:fluffychat/utils/device_report.dart';
import 'package:fluffychat/utils/phone_setup.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> showPhoneSetup(
  BuildContext context,
  Client client,
  List<PhoneSetupItem> problems,
) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (context) => PhoneSetupDialog(client: client, problems: problems),
);

class PhoneSetupDialog extends StatefulWidget {
  final Client client;
  final List<PhoneSetupItem> problems;

  const PhoneSetupDialog({
    required this.client,
    required this.problems,
    super.key,
  });

  @override
  State<PhoneSetupDialog> createState() => _PhoneSetupDialogState();
}

class _PhoneSetupDialogState extends State<PhoneSetupDialog>
    with WidgetsBindingObserver {
  /// Весь список, с которого начали: исправленное остаётся в нём с галочкой.
  late final List<PhoneSetupItem> _items = widget.problems;
  late final Set<PhoneSetupId> _selected = {for (final p in _items) p.id};
  final Set<PhoneSetupId> _fixed = {};

  PhoneSetupId? _current;
  bool _running = false;
  bool _finished = false;

  bool _away = false;
  Completer<void>? _left;
  Completer<void>? _back;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Системное окно «Разрешить?» или настройки поверх чата: чат перестаёт
  // быть активным, а когда окно закрыли — становится активным снова.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _away = false;
      final back = _back;
      if (back != null && !back.isCompleted) back.complete();
    } else {
      _away = true;
      final left = _left;
      if (left != null && !left.isCompleted) left.complete();
    }
  }

  /// Открыть системное окно и дождаться, пока человек с ним закончит.
  /// false — окно не появилось.
  Future<bool> _openAndWait(Future<void> Function() open) async {
    final left = _left = Completer<void>();
    final back = _back = Completer<void>();
    try {
      await open().timeout(const Duration(minutes: 5));
    } catch (e, s) {
      Logs().w('Phone setup step failed', e, s);
    }
    // Окно могло не появиться вовсе — тогда идём дальше.
    if (!left.isCompleted) {
      await Future.any([
        left.future,
        Future.delayed(const Duration(milliseconds: 1500)),
      ]);
    }
    if (_away && !back.isCompleted) {
      await Future.any([
        back.future,
        Future.delayed(const Duration(minutes: 10)),
      ]);
    }
    // Android записывает ответ не мгновенно.
    await Future.delayed(const Duration(milliseconds: 500));
    return left.isCompleted;
  }

  Future<bool> _isFixed(PhoneSetupId id) async =>
      !(await PhoneSetup.problems()).any((p) => p.id == id);

  Future<bool> _explain(PhoneSetupItem item) async =>
      await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: Text(item.title),
          content: Text(item.instruction!),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Пропустить'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Открыть'),
            ),
          ],
        ),
      ) ??
      false;

  Future<bool> _askDone() async =>
      await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('Получилось включить?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Нет'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Да, включил'),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _run() async {
    setState(() => _running = true);
    for (final item in _items) {
      if (!mounted) return;
      if (!_selected.contains(item.id) || _fixed.contains(item.id)) continue;
      setState(() => _current = item.id);

      if (item.instruction != null) {
        if (!await _explain(item) || !mounted) continue;
      }
      final asked = await _openAndWait(item.fix);
      if (!mounted) return;

      if (item.id == PhoneSetupId.autoStart) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(
          DeviceReport.autoStartAskedKey,
          (prefs.getInt(DeviceReport.autoStartAskedKey) ?? 0) + 1,
        );
        if (!mounted) return;
        // Включён ли автозапуск, телефон не сообщает — спрашиваем человека.
        if (await _askDone()) {
          await PhoneSetup.markAutoStartDone();
          _fixed.add(item.id);
        }
        continue;
      }

      var ok = await _isFixed(item.id);
      final fallback = item.fallback;
      // Окно было, но человек отказал — не настаиваем. Окна не было (Android
      // не показывает его после двух отказов) — открываем настройки.
      if (!ok && !asked && fallback != null && mounted) {
        await _openAndWait(fallback);
        ok = await _isFixed(item.id);
      }
      if (ok) _fixed.add(item.id);
    }
    if (!mounted) return;
    setState(() {
      _current = null;
      _running = false;
      _finished = true;
    });
    // Администратор сразу видит, что телефон настроен.
    DeviceReport.send(widget.client, reason: 'setup').ignore();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final allFixed = _items.every((item) => _fixed.contains(item.id));
    return PopScope(
      canPop: !_running,
      child: AlertDialog(
        icon: Icon(
          _finished && allFixed
              ? Icons.check_circle_outlined
              : Icons.phonelink_setup_outlined,
          size: 32,
        ),
        title: Text(
          !_finished
              ? 'Настроить телефон'
              : allFixed
              ? 'Готово, всё включено'
              : 'Включено не всё',
        ),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!_finished)
                  const Text(
                    'Чтобы звонки и сообщения приходили вовремя, а чат '
                    'обновлялся сам, нужно включить:',
                  )
                else if (!allFixed)
                  const Text(
                    'Остальное можно включить позже: Настройки → Звонки.',
                  ),
                const SizedBox(height: 8),
                for (final item in _items)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: SizedBox.square(
                      dimension: 40,
                      child: Center(child: _mark(item, theme)),
                    ),
                    title: Text(item.title, style: theme.textTheme.titleSmall),
                    subtitle: Text(item.text),
                    onTap: _running || _finished
                        ? null
                        : () => _toggle(item.id),
                  ),
                if (!_finished) ...[
                  const SizedBox(height: 8),
                  Text(
                    _running
                        ? 'В окнах телефона нажимайте «Разрешить».'
                        : 'Телефон спросит подтверждение — нажимайте '
                              '«Разрешить».',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: _finished
            ? [
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Закрыть'),
                ),
              ]
            : [
                TextButton(
                  onPressed: _running
                      ? null
                      : () => Navigator.of(context).pop(),
                  child: const Text('Не сейчас'),
                ),
                FilledButton(
                  onPressed: _running || _selected.isEmpty ? null : _run,
                  child: Text(
                    _selected.length == _items.length
                        ? 'Разрешить всё'
                        : 'Разрешить',
                  ),
                ),
              ],
      ),
    );
  }

  void _toggle(PhoneSetupId id) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  Widget _mark(PhoneSetupItem item, ThemeData theme) {
    if (_fixed.contains(item.id)) {
      return const Icon(Icons.check_circle, color: Color(0xFF1F7A38));
    }
    if (_current == item.id) {
      return const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    if (_finished) {
      return Icon(Icons.error_outline, color: theme.colorScheme.error);
    }
    return Checkbox(
      value: _selected.contains(item.id),
      onChanged: _running ? null : (_) => _toggle(item.id),
    );
  }
}
