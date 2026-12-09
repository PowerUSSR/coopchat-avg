// АлХиТех: ограничение показа экрана на весь сервер.
// Не больше 3 одновременных показов во всех звонках от 3 человек
// и не больше 3 — во всех звонках один на один. Считает наш сервер
// (служба alchetech-av спрашивает звонковый сервер LiveKit).

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

class ScreenShareSlot {
  final bool allowed;
  final int active;
  final int limit;
  const ScreenShareSlot(this.allowed, this.active, this.limit);
}

class ScreenShareLimit {
  /// Если проверка недоступна — показ разрешаем, чтобы не мешать работе.
  static Future<ScreenShareSlot> request(
    Client client, {
    required bool group,
  }) async {
    final homeserver = client.homeserver;
    final token = client.accessToken;
    if (homeserver == null || token == null) {
      return const ScreenShareSlot(true, 0, 3);
    }
    try {
      final response = await http
          .post(
            homeserver.resolve('/av/v1/share'),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'group': group}),
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) {
        return const ScreenShareSlot(true, 0, 3);
      }
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      if (json is! Map) return const ScreenShareSlot(true, 0, 3);
      return ScreenShareSlot(
        json['allowed'] != false,
        json['active'] is int ? json['active'] as int : 0,
        json['limit'] is int ? json['limit'] as int : 3,
      );
    } catch (e) {
      Logs().w('[ScreenShareLimit] check unavailable', e);
      return const ScreenShareSlot(true, 0, 3);
    }
  }
}
