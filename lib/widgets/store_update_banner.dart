// АлХиТех: плашка «Вышло обновление» над списком чатов.
//
// Обычно магазин «АлХиТех Приложения» обновляет чат сам, и плашки человек не
// видит. Она появляется, только если сам он не справился:
//  - Android старше 12-го: там установку всегда подтверждает человек;
//  - магазину не разрешили работать в фоне;
//  - прошли сутки, а обновление так и не встало.
// Нажатие сразу открывает магазин.

import 'dart:convert';

import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/utils/platform_infos.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class StoreUpdateBanner extends StatefulWidget {
  const StoreUpdateBanner({super.key});

  @override
  State<StoreUpdateBanner> createState() => _StoreUpdateBannerState();
}

class _StoreUpdateBannerState extends State<StoreUpdateBanner>
    with WidgetsBindingObserver {
  static const _catalogUrl =
      'https://chatcoop.a-vago.ru/dl/vw33759ty1ulx9y1gc4p/store/store.json';
  static const _package = 'ru.alchetech.chat';

  static const _seenBuildKey = 'ru.alchetech.update_banner.build';
  static const _seenAtKey = 'ru.alchetech.update_banner.seen_at';
  static const _hiddenUntilKey = 'ru.alchetech.update_banner.hidden_until';

  /// Каталог спрашиваем не чаще раза в час. Общее на всё приложение: список
  /// чатов пересоздаётся при каждом возврате из переписки.
  static DateTime? _checkedAt;
  static int? _latestBuild;

  bool _visible = false;

  @override
  void initState() {
    super.initState();
    if (!PlatformInfos.isAndroid) return;
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    try {
      final show = await _shouldShow();
      if (mounted && show != _visible) setState(() => _visible = show);
    } catch (e) {
      // Нет связи — не повод беспокоить человека.
      Logs().v('Update banner check failed', e);
    }
  }

  Future<bool> _shouldShow() async {
    final latest = await _loadLatestBuild();
    final own = int.tryParse((await PackageInfo.fromPlatform()).buildNumber);
    if (latest == null || own == null || own >= latest) return false;

    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (prefs.getInt(_seenBuildKey) != latest) {
      // О новой сборке узнали впервые: отсчитываем сутки, «скрыто» от
      // прошлой сборки больше не действует.
      await prefs.setInt(_seenBuildKey, latest);
      await prefs.setInt(_seenAtKey, now);
      await prefs.remove(_hiddenUntilKey);
    }
    if (now < (prefs.getInt(_hiddenUntilKey) ?? 0)) return false;

    final state = await AndroidSystem.fullState();
    final storeBackground = state['storeBackground'];
    // Магазина на телефоне нет — открывать нечего.
    if (storeBackground == null) return false;
    final sdk = state['sdk'];
    final canUpdateSilently =
        storeBackground == true && sdk is int && sdk >= 31;
    if (!canUpdateSilently) return true;
    final seenAt = prefs.getInt(_seenAtKey) ?? now;
    return now - seenAt > const Duration(days: 1).inMilliseconds;
  }

  /// Последняя сборка, выпущенная для всех (канал «Стабильный»).
  Future<int?> _loadLatestBuild() async {
    final checkedAt = _checkedAt;
    if (checkedAt != null &&
        DateTime.now().difference(checkedAt) < const Duration(hours: 1)) {
      return _latestBuild;
    }
    final response = await http
        .get(Uri.parse(_catalogUrl), headers: {'Cache-Control': 'no-cache'})
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) return _latestBuild;
    final catalog = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
    for (final app in catalog['apps'] as List? ?? const []) {
      if (app is! Map || app['package'] != _package) continue;
      final channels = app['channels'];
      final stable = channels is Map ? channels['stable'] : null;
      final build = stable is Map ? stable['build'] : null;
      if (build is int) _latestBuild = build;
    }
    _checkedAt = DateTime.now();
    return _latestBuild;
  }

  Future<void> _hide() async {
    setState(() => _visible = false);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      _hiddenUntilKey,
      DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
    );
  }

  void _openStore() => AndroidSystem.launchPackage(AndroidSystem.storePackage);

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final textColor = theme.colorScheme.onPrimaryContainer;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Material(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _openStore,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
            child: Row(
              children: [
                Icon(Icons.system_update_outlined, color: textColor),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Вышло обновление чата',
                        style: TextStyle(
                          color: textColor,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Нажмите, чтобы открыть магазин и обновить',
                        style: TextStyle(color: textColor, fontSize: 13),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Скрыть до завтра',
                  icon: Icon(Icons.close, size: 20, color: textColor),
                  onPressed: _hide,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
