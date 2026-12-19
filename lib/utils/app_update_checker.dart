// SPDX-License-Identifier: AGPL-3.0-or-later
//
// АлХиТех Чат: окно «Доступно обновление» на Android убрано.
// Чат на Android обновляет магазин «АлХиТех Приложения» — тихо, без окон.
// Класс оставлен пустым, чтобы не трогать места, где он вызывается
// (в том числе правки сборки для Windows).

import 'package:material_ui/material_ui.dart';

abstract class AppUpdateChecker {
  static Future<void> check(BuildContext context) async {}
}
