// SPDX-License-Identifier: AGPL-3.0-or-later
//
// АлХиТех Чат: проверка обновлений приложения на Android.
// Приложение читает файл с номером последней сборки на сервере компании
// и, если он больше своего, предлагает обновиться.

import 'dart:convert';

import 'package:fluffychat/utils/platform_infos.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher_string.dart';

abstract class AppUpdateChecker {
  static const String androidInfoUrl =
      'https://chatcoop.a-vago.ru/dl/vw33759ty1ulx9y1gc4p/android-version.json';

  static bool _checkedThisLaunch = false;

  static Future<void> check(BuildContext context) async {
    if (_checkedThisLaunch || !PlatformInfos.isAndroid) return;
    _checkedThisLaunch = true;
    try {
      final response = await http
          .get(Uri.parse(androidInfoUrl))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) return;
      final data = jsonDecode(response.body) as Map<String, Object?>;
      final latestBuild = (data['build'] as num).toInt();
      final downloadUrl = data['url'] as String;

      final info = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(info.buildNumber) ?? 0;
      if (latestBuild <= currentBuild) return;
      if (!context.mounted) return;

      final update = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.system_update_outlined),
          title: const Text('Доступно обновление'),
          content: const Text(
            'Вышла новая версия «АлХиТех Чат». Установить сейчас?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Позже'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Обновить'),
            ),
          ],
        ),
      );
      if (update == true) {
        await launchUrlString(downloadUrl, mode: LaunchMode.externalApplication);
      }
    } catch (e, s) {
      Logs().w('Unable to check for app updates', e, s);
    }
  }
}
