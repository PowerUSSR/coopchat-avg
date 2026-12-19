// АлХиТех: «Собеседник отклонил звонок».
// Когда в личном чате нажимают «Отклонить», звонящему уходит короткое
// служебное сообщение напрямую на его устройства (не в переписку).
// Звонящий, получив его, сразу завершает свой звонок, а не ждёт минуту.

import 'package:matrix/matrix.dart';

abstract class CallDecline {
  static const String eventType = 'ru.alchetech.call_decline';

  static Future<void> send(Room room) async {
    final partner = room.directChatMatrixID;
    if (partner == null) return;
    try {
      await room.client.sendToDevice(
        eventType,
        room.client.generateUniqueTransactionId(),
        {
          partner: {
            '*': {'room_id': room.id},
          },
        },
      );
    } catch (e, s) {
      Logs().w('Unable to send call decline', e, s);
    }
  }

  /// Пришёл ли отказ от собеседника в этом личном чате.
  static Stream<void> onDeclined(Room room) => room.client.onToDeviceEvent.stream
      .where(
        (e) =>
            e.type == eventType &&
            e.sender == room.directChatMatrixID &&
            e.content['room_id'] == room.id,
      )
      .map((_) {});
}
