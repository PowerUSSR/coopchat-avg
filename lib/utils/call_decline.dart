// АлХиТех: «Собеседник отклонил звонок».
// Когда в личном чате нажимают «Отклонить», звонящему уходит короткое
// служебное сообщение напрямую на его устройства (не в переписку).
// Звонящий, получив его, сразу завершает свой звонок, а не ждёт минуту.
//
// Кроме того, отказ отмечается в самой комнате — чтобы в переписке у обоих
// стояло «Отклонён», а остальные устройства этого же человека перестали
// звонить. Отметка служебная: уведомлений и непрочитанных она не создаёт.

import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call_member.dart';
import 'package:matrix/matrix.dart';

abstract class CallDecline {
  static const String eventType = 'ru.alchetech.call_decline';

  /// Поле отметки об отказе: номер отклонённого звонка.
  static const String declinedKey = 'ru.alchetech.declined';

  /// Это отметка «отклонил», а не «вошёл в звонок».
  static bool isDecline(StrippedStateEvent event) =>
      event.content[declinedKey] is String;

  /// Отклонил ли [userId] звонок [ringId] (с любого устройства).
  static bool hasDeclined(Room room, String ringId, String? userId) =>
      room.states[MatrixRtcCallMember.eventType]?.values.any(
        (e) => e.senderId == userId && e.content[declinedKey] == ringId,
      ) ??
      false;

  /// [ringId] — номер события «звонок», который отклонили.
  static Future<void> send(Room room, {String? ringId}) async {
    final partner = room.directChatMatrixID;
    if (partner == null) return;
    // Звонящему — сразу, отметка в комнате — следом, не задерживая.
    await Future.wait([
      _notifyCaller(room, partner),
      if (ringId != null) _markInRoom(room, ringId),
    ]);
  }

  static Future<void> _markInRoom(Room room, String ringId) async {
    try {
      // Тот же тип события, что у отметок «я в звонке»: на него у всех есть
      // право. Ключ отдельный, поэтому участником звонка никто не становится.
      await room.client.setRoomStateWithKey(
        room.id,
        MatrixRtcCallMember.eventType,
        '_${room.client.userID}_${room.client.deviceID}_decline',
        {declinedKey: ringId},
      );
    } catch (e, s) {
      Logs().w('Unable to mark the call as declined', e, s);
    }
  }

  static Future<void> _notifyCaller(Room room, String partner) async {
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
