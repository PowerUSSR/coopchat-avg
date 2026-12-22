// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ui';

import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call.dart';
import 'package:fluffychat/utils/notifications/notification_avatar_extension.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:matrix/matrix.dart';
import 'package:uuid/uuid.dart';

Future<CallKitParams> buildFluffyChatCallKitParams(
  Room room, {
  L10n? l10n,
  MatrixRtcCallIntent intent = .video,
  Duration timeout = RtcNotificationContent.defaultLifetime,
  String? ringId,
}) async {
  l10n ??= await lookupL10n(PlatformDispatcher.instance.locale);
  // АлХиТех: в личном чате аватарка — это фото собеседника. Если его данные
  // ещё не загружены, без этого на экране звонка была бы только буква.
  final partner = room.directChatMatrixID;
  var avatarMxc = room.avatar;
  if (partner != null && avatarMxc == null) {
    try {
      final user = await room
          .requestUser(partner, ignoreErrors: true)
          .timeout(const Duration(seconds: 3));
      avatarMxc = user?.avatarUrl ?? room.avatar;
    } catch (_) {}
  }
  if (partner != null && avatarMxc == null) {
    // Запасной путь: фото из профиля собеседника напрямую с сервера.
    try {
      final profile = await room.client
          .getProfileFromUserId(partner)
          .timeout(const Duration(seconds: 3));
      avatarMxc = profile.avatarUrl;
    } catch (_) {}
  }
  final avatarUrl = await avatarMxc?.getThumbnailUri(
    room.client,
    width: notificationAvatarDimension,
    height: notificationAvatarDimension,
    method: ThumbnailMethod.crop,
  );

  return CallKitParams(
    id: Uuid().v4(),
    extra: {
      'roomId': room.id,
      'clientName': room.client.clientName,
      'intent': intent.name,
      // Номер события «звонок» — чтобы отметить отказ именно от него.
      'ring': ?ringId,
      // Когда начался звонок: по нему отличаем свежий от забытого в списке.
      'at': DateTime.now().millisecondsSinceEpoch.toString(),
    },
    appName: AppSettings.applicationName.value,
    nameCaller: room.getLocalizedDisplayname(),
    avatar: avatarUrl?.toString(),
    handle: switch (intent) {
      MatrixRtcCallIntent.voice => 'Аудиозвонок · АлХиТех Чат',
      MatrixRtcCallIntent.video => 'Видеозвонок · АлХиТех Чат',
    },
    type: intent.callKitType,
    duration: timeout.inMilliseconds,
    headers: avatarUrl == null
        ? null
        : {'authorization': 'Bearer ${room.client.accessToken}'},
    missedCallNotification: NotificationParams(
      showNotification: true,
      isShowCallback: true,
      subtitle: l10n.missedCall,
      callbackText: l10n.callBack,
    ),
    callingNotification: NotificationParams(
      showNotification: true,
      isShowCallback: true,
      subtitle: l10n.waitingForParticipant,
      callbackText: l10n.hangUp,
    ),
    android: AndroidParams(
      // АлХиТех: полноэкранный звонок в фирменных цветах (макет «Входящий звонок»).
      isShowFullLockedScreen: true,
      isImportant: true,
      isShowLogo: false,
      backgroundColor: '#10301C',
      textColor: '#FFFFFF',
      actionColor: '#1F7A38',
      textAccept: 'Принять',
      textDecline: 'Отклонить',
      ringtonePath: 'system_ringtone_default',
      incomingCallNotificationChannelName: l10n.incomingCall,
      missedCallNotificationChannelName: l10n.missedCall,
    ),
    ios: IOSParams(
      iconName: 'LaunchImage',
      handleType: 'generic',
      supportsVideo: intent == .video,
      maximumCallGroups: 1,
      maximumCallsPerCallGroup: 1,
      supportsDTMF: false,
      supportsHolding: false,
      supportsGrouping: false,
      supportsUngrouping: false,
      includesCallsInRecents: true,
      ringtonePath: 'system_ringtone_default',
      audioSessionMode: switch (intent) {
        .video => 'videoChat',
        .voice => 'voiceChat',
      },
      audioSessionActive: true,
      audioSessionPreferredSampleRate: 44100.0,
      audioSessionPreferredIOBufferDuration: 0.005,
    ),
  );
}
