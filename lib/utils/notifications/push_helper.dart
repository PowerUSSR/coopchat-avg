// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:collection/collection.dart';
import 'package:fluffychat/config/app_config.dart';
import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/utils/call_decline.dart';
import 'package:fluffychat/utils/call_log.dart';
import 'package:fluffychat/utils/device_report.dart';
import 'package:fluffychat/utils/client_manager.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/call_history.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call_member.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:fluffychat/utils/notifications/call_kit_params.dart';
import 'package:fluffychat/utils/notifications/notification_avatar_extension.dart';
import 'package:fluffychat/utils/notifications/notification_background_handler.dart';
import 'package:fluffychat/utils/platform_infos.dart';
import 'package:fluffychat/utils/start_push_foreground_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_new_badger/flutter_new_badger.dart';
import 'package:flutter_shortcuts_new/flutter_shortcuts_new.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart' hide Result;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synchronized/synchronized.dart';

final Map<String, DateTime> lastReceivedPushNotification = {};

final _pushLock = Lock();

/// АлХиТех: что узнали об уведомлении по ходу обработки — для отчёта.
class _PushTrace {
  final DateTime receivedAt = DateTime.now();
  String kind = 'msg';
  DateTime? sentAt;
  String? error;
  int retries = 0;
  Map<String, Object?> state = const {};

  Future<void> save() => PushLog.add(
    kind: kind,
    receivedAt: receivedAt,
    took: DateTime.now().difference(receivedAt),
    sentAt: sentAt,
    error: error,
    retries: retries,
    state: state,
  );
}

Future<void> pushHelper(
  PushNotification notification, {
  List<Client>? clients,
  L10n? l10n,
  String? activeRoomId,
  required FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin,
}) async {
  l10n ??= await lookupL10n(PlatformDispatcher.instance.locale);
  // АлХиТех: для технического отчёта — когда телефон получил последний пуш
  // и что с ним было дальше. На показ уведомления это не влияет.
  final trace = _PushTrace();
  final stateFuture = AndroidSystem.briefState().then((s) => trace.state = s);
  await DeviceReport.markPushReceived();

  try {
    await _pushLock.synchronized(
      () => _tryPushHelper(
        notification,
        clients: clients,
        l10n: l10n,
        activeRoomId: activeRoomId,
        flutterLocalNotificationsPlugin: flutterLocalNotificationsPlugin,
        trace: trace,
      ).timeout(const Duration(seconds: 45)),
    );
  } catch (e, s) {
    trace.error = e.runtimeType.toString();
    if (e is TimeoutException || e is IOException) {
      await DeviceReport.logError('push', e);
    }
    if (e.toString() == 'Exception: Client is not logged in.') {
      Logs().w('Ignore push notification, when not logged in', e);
      return;
    }
    // Event was redacted or is not accessible anymore.
    if (e.toString() ==
        'Exception: Unable to find event for this push notification!') {
      Logs().w('Ignore push notification for unavailable event', e);
      return;
    }
    if (PlatformInfos.isAndroid &&
        e is! TimeoutException &&
        e is! IOException &&
        e is! http.ClientException &&
        e is! MatrixException) {
      Logs().e('Push Helper has crashed! Writing into temporary file...', e, s);
      final store = await SharedPreferences.getInstance();
      await store.setStringList(AppConfig.pushHelperCrashReportKey, [
        e.toString(),
        s.toString(),
      ]);
    }

    if (notification.roomId != null) {
      await flutterLocalNotificationsPlugin.show(
        id: notification.notificationId,
        title: l10n.newMessageInFluffyChat,
        body: l10n.openAppToReadMessages,
        notificationDetails: NotificationDetails(
          iOS: DarwinNotificationDetails(
            threadIdentifier:
                '${notification.clientName}_${notification.roomId}',
          ),
          android: AndroidNotificationDetails(
            AppConfig.pushNotificationsChannelId,
            l10n.incomingMessages,
            number: notification.counts?.unread,
            ticker: l10n.unreadChatsInApp(
              AppSettings.applicationName.value,
              (notification.counts?.unread ?? 0).toString(),
            ),
            importance: Importance.high,
            priority: Priority.max,
            shortcutId: notification.roomId,
            category: AndroidNotificationCategory.message,
            groupKey: notification.clientName,
          ),
        ),
      );
    }
    if (e is TimeoutException ||
        e is IOException ||
        e is http.ClientException) {
      return;
    }
    rethrow;
  } finally {
    await stateFuture;
    await trace.save();
    if (!_pushLock.locked) ForegroundServices.stopService('background_push');
  }
}

Future<void> _tryPushHelper(
  PushNotification notification, {
  List<Client>? clients,
  L10n? l10n,
  String? activeRoomId,
  required FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin,
  required _PushTrace trace,
}) async {
  final isBackgroundMessage = clients == null;
  Logs().v(
    'Push helper has been started (background=$isBackgroundMessage).',
    notification.toJson(),
  );

  final clientName = notification.clientName;
  final store = await AppSettings.init();

  final client = clientName == null
      ? (clients?.first ??
            (await ClientManager.getClients(
              initialize: false,
              store: store,
            )).first)
      : (clients?.firstWhereOrNull(
              (client) => client.clientName == clientName,
            ) ??
            await ClientManager.createClient(clientName, store));

  lastReceivedPushNotification[client.clientName] = DateTime.now();

  l10n ??= await L10n.delegate.load(PlatformDispatcher.instance.locale);

  Logs().v('Load event...');
  final event = await _loadPushEvent(client, notification, trace);

  updateAppBadge(notification.counts?.unread ?? 0);

  if (event == null) {
    Logs().v('Notification is a clearing indicator.');
    trace.kind = 'clear';
    if (client.syncPending) return;
    if (clients?.length == 1 && (notification.counts?.unread == 0)) {
      await flutterLocalNotificationsPlugin.cancelAll();
    } else {
      // Make sure client is fully loaded and synced before dismiss notifications:
      await client.roomsLoading;
      await client
          .oneShotSync()
          .timeout(const Duration(seconds: 8))
          .catchError((_) => null);
      // Связи могло не быть — тогда убирать пока нечего.
      final syncUpdate = client.onSync.value;
      final userId = client.userID;
      if (syncUpdate == null || userId == null) return;
      await cancelNotificationsOnSync(
        syncUpdate,
        client.clientName,
        userId,
        l10n,
        flutterLocalNotificationsPlugin,
      );
    }
    return;
  }

  Logs().v('Push helper got notification event of type ${event.type}.');
  // Время из самого уведомления: event_id_only — событие взято с сервера,
  // значит это время сервера.
  trace.sentAt = event.originServerTs;
  if (event.type == EventTypes.Encrypted) trace.error = 'не расшифровано';

  if (!client.pushruleEvaluator.match(event).notify) {
    Logs().i('Push helper: filtered by client-side push rules.');
    return;
  }

  if (event.type == RtcNotificationContent.eventType &&
      event.tryParseRtcNotificationContent()?.notificationType == .ring &&
      PlatformInfos.isMobile) {
    trace.kind = 'call';
    // АлХиТех: пока телефон звонит, держим фоновую службу включённой. Иначе
    // на телефонах с жёсткой экономией (TECNO, Huawei) Android выгружает
    // процесс сразу после показа звонка: мелодия обрывается, а то, что
    // звонящий положил трубку, становится некому заметить. Включаем до конца
    // обработки уведомления, чтобы служба не успела выключиться между ними.
    ForegroundServices.startService('incoming_call');
    // Ошибка здесь не должна валить фоновую задачу: вместе с ней
    // оборвалась бы и мелодия звонка.
    _showIncomingCall(event, l10n, trace.receivedAt)
        .catchError((Object e, StackTrace s) {
          Logs().e('Unable to show incoming call', e, s);
        })
        .whenComplete(() => ForegroundServices.stopService('incoming_call'));
    return;
  }

  if (notification.roomId != null &&
      activeRoomId == notification.roomId &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
    Logs().v('Room is in foreground. Stop push helper here.');
    return;
  }

  final matrixLocals = MatrixLocals(l10n);

  // Calculate the body
  final body = event.type == EventTypes.Encrypted
      ? l10n.newMessageInFluffyChat
      // АлХиТех: групповой звонок. Без этого — «Неизвестное событие …».
      : event.isCallEvent
      ? CallSummary.preview(event)
      : event.calcLocalizedBody(
          matrixLocals,
          plaintextBody: true,
          hideReply: true,
          hideEdit: true,
          removeMarkdown: true,
        );

  // The person object for the android message style notification
  final avatar = event.room.avatar;
  final senderAvatar =
      event.senderFromMemoryOrFallback.avatarUrl ??
      (event.room.isDirectChat ? avatar : null);

  final ownUser = event.room.unsafeGetUserFromMemoryOrFallback(client.userID!);

  // АлХиТех: фото качаем одновременно. По очереди на слабой сети это
  // задерживало каждое уведомление до девяти секунд.
  final [userAvatarFile, roomAvatarFile, senderAvatarFile] = await Future.wait([
    client.tryDownloadNotificationAvatar(ownUser.avatarUrl),
    client.tryDownloadNotificationAvatar(
      avatar ?? (event.room.isDirectChat ? senderAvatar : null),
    ),
    client.tryDownloadNotificationAvatar(senderAvatar),
  ]);

  final id = '${client.clientName}_${notification.roomId}'.hashCode;

  final senderName = event.senderFromMemoryOrFallback.calcDisplayname();
  // Show notification

  final newMessage = Message(
    body,
    event.originServerTs,
    Person(
      bot: event.messageType == MessageTypes.Notice,
      key: event.senderId,
      name: senderName,
      icon: senderAvatarFile == null
          ? null
          : ByteArrayAndroidIcon(senderAvatarFile),
    ),
  );

  final messagingStyleInformation = PlatformInfos.isAndroid
      ? await AndroidFlutterLocalNotificationsPlugin()
            .getActiveNotificationMessagingStyle(id: id)
      : null;
  messagingStyleInformation?.messages?.add(newMessage);

  final roomName = event.room.getLocalizedDisplayname(MatrixLocals(l10n));

  final notificationGroupId = event.room.isDirectChat
      ? 'directChats'
      : 'groupChats';
  final groupName = event.room.isDirectChat ? l10n.directChats : l10n.groups;

  final messageRooms = AndroidNotificationChannelGroup(
    notificationGroupId,
    groupName,
  );
  final roomsChannel = AndroidNotificationChannel(
    event.room.id,
    roomName,
    groupId: notificationGroupId,
  );

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >()
      ?.createNotificationChannelGroup(messageRooms);
  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >()
      ?.createNotificationChannel(roomsChannel);

  final androidPlatformChannelSpecifics = AndroidNotificationDetails(
    AppConfig.pushNotificationsChannelId,
    l10n.incomingMessages,
    number: notification.counts?.unread,
    category: AndroidNotificationCategory.message,
    shortcutId: event.room.id,
    styleInformation:
        messagingStyleInformation ??
        MessagingStyleInformation(
          Person(
            name: ownUser.calcDisplayname(),
            icon: userAvatarFile == null
                ? null
                : ByteArrayAndroidIcon(userAvatarFile),
            key: event.room.client.userID,
          ),
          conversationTitle: event.room.isDirectChat ? null : roomName,
          groupConversation: !event.room.isDirectChat,
          messages: [newMessage],
        ),
    ticker: event.room.isDirectChat
        ? body
        : l10n.senderMessage(senderName, body),
    importance: Importance.high,
    priority: Priority.max,
    groupKey: client.clientName,
    actions: switch (event.type) {
      EventTypes.Message ||
      EventTypes.Encrypted ||
      EventTypes.Sticker => <AndroidNotificationAction>[
        AndroidNotificationAction(
          FluffyChatNotificationActions.reply.name,
          l10n.reply,
          inputs: [AndroidNotificationActionInput(label: l10n.writeAMessage)],
          allowGeneratedReplies: true,
          semanticAction: SemanticAction.reply,
        ),
        AndroidNotificationAction(
          FluffyChatNotificationActions.markAsRead.name,
          l10n.markAsRead,
          semanticAction: SemanticAction.markAsRead,
        ),
        AndroidNotificationAction(
          FluffyChatNotificationActions.mute.name,
          l10n.mute,
          semanticAction: SemanticAction.mute,
        ),
      ],
      RtcNotificationContent.eventType => [
        AndroidNotificationAction(
          FluffyChatNotificationActions.enterCall.name,
          l10n.enterCall,
          semanticAction: SemanticAction.call,
        ),
      ],
      _ => null,
    },
  );
  final iOSAttachmentPath = PlatformInfos.isIOS
      ? await client.getIosNotificationAvatar(event.room.avatar)
      : null;
  final iOSPlatformChannelSpecifics = DarwinNotificationDetails(
    threadIdentifier: '${notification.clientName}_${notification.roomId}',
    attachments: iOSAttachmentPath == null
        ? null
        : [
            DarwinNotificationAttachment(
              iOSAttachmentPath,
              identifier: 'image',
            ),
          ],
  );
  final platformChannelSpecifics = NotificationDetails(
    android: androidPlatformChannelSpecifics,
    iOS: iOSPlatformChannelSpecifics,
  );

  final title = event.room.getLocalizedDisplayname(MatrixLocals(l10n));

  if (PlatformInfos.isAndroid && messagingStyleInformation == null) {
    await _setShortcut(event, l10n, title, roomAvatarFile);
  }

  final needsTitleAndBody = !PlatformInfos.isAndroid;

  await flutterLocalNotificationsPlugin.show(
    id: notification.notificationId,
    title: needsTitleAndBody ? title : null,
    body: needsTitleAndBody ? body : null,
    notificationDetails: platformChannelSpecifics,
    payload: FluffyChatPushPayload(
      client.clientName,
      event.room.id,
      event.eventId,
    ).toString(),
  );

  // Send summary notification on Android
  if (PlatformInfos.isAndroid) {
    await updateSummaryNotification(
      clientName: client.clientName,
      l10n: l10n,
      flutterLocalNotificationsPlugin: flutterLocalNotificationsPlugin,
    );
  }
  Logs().v('Push helper has been completed!');
}

void updateAppBadge(int unreadCount) {
  if (PlatformInfos.isAndroid || PlatformInfos.isMacOS || PlatformInfos.isIOS) {
    if (unreadCount == 0) {
      FlutterNewBadger.removeBadge();
    } else {
      FlutterNewBadger.setBadge(unreadCount);
    }
    return;
  }
}

Future<void> updateSummaryNotification({
  required FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin,
  required String clientName,
  required L10n l10n,
}) async {
  final activeNotifications =
      (await flutterLocalNotificationsPlugin.getActiveNotifications())
          .where((n) => n.groupKey == clientName && n.id != clientName.hashCode)
          .toList();

  if (activeNotifications.isEmpty) {
    await flutterLocalNotificationsPlugin.cancel(id: clientName.hashCode);
    return;
  }

  if (activeNotifications.any(
    (notification) => notification.id == clientName.hashCode,
  )) {
    // Already have a visible summary notification!
    return;
  }

  await flutterLocalNotificationsPlugin.show(
    id: clientName.hashCode,
    notificationDetails: NotificationDetails(
      android: AndroidNotificationDetails(
        AppConfig.pushNotificationsChannelId,
        l10n.incomingMessages,
        groupKey: clientName,
        setAsGroupSummary: true,
        styleInformation: InboxStyleInformation(
          activeNotifications.map((n) => n.body ?? '').toList(),
        ),
        autoCancel: false,
        silent: true,
      ),
    ),
  );
}

class FluffyChatPushPayload {
  final String? clientName, roomId, eventId;

  FluffyChatPushPayload(this.clientName, this.roomId, this.eventId);

  factory FluffyChatPushPayload.fromString(String payload) {
    final parts = payload.split('|');
    if (parts.length != 3) {
      return FluffyChatPushPayload(null, null, null);
    }
    return FluffyChatPushPayload(parts.first, parts[1], parts[2]);
  }

  @override
  String toString() => '$clientName|$roomId|$eventId';
}

/// Creates a shortcut for Android platform but does not block displaying the
/// notification. This is optional but provides a nicer view of the
/// notification popup.
Future<void> _setShortcut(
  Event event,
  L10n l10n,
  String title,
  Uint8List? avatarFile,
) async {
  final flutterShortcuts = FlutterShortcuts();
  await flutterShortcuts.initialize(debug: !kReleaseMode);
  await flutterShortcuts.pushShortcutItem(
    shortcut: ShortcutItem(
      id: event.room.id,
      action: AppConfig.inviteLinkPrefix + event.room.id,
      shortLabel: title,
      conversationShortcut: true,
      icon: avatarFile == null ? null : base64Encode(avatarFile),
      shortcutIconAsset: avatarFile == null
          ? ShortcutIconAsset.androidAsset
          : ShortcutIconAsset.memoryAsset,
      isImportant: event.room.isFavourite,
    ),
  );
}

extension on PushNotification {
  String? get clientName =>
      devices?.firstOrNull?.data?.tryGet<String>('client_name');
  int get notificationId {
    final roomId = this.roomId;
    if (roomId == null) return 0;
    final clientName = this.clientName;
    if (PlatformInfos.isCupertinoStyle) {
      return '${clientName}_${roomId}_$eventId'.hashCode;
    }
    if (clientName == null) return roomId.hashCode;
    return '${clientName}_$roomId'.hashCode;
  }
}

/// АлХиТех: телефон только что проснулся, и сеть у него часто поднимается
/// через секунду-другую. Одна неудачная попытка узнать, что пришло, раньше
/// превращала звонок в беззвучное «Новое сообщение» — теперь пробуем трижды.
Future<Event?> _loadPushEvent(
  Client client,
  PushNotification notification,
  _PushTrace trace,
) async {
  for (var attempt = 1; ; attempt++) {
    try {
      final event = await client.getEventByPushNotification(
        notification,
        storeInDatabase: false,
      );
      // Ключ к сообщению иногда приходит на секунду позже самого сообщения.
      // Ждём его: нерасшифрованный звонок не зазвонит, а вместо текста
      // сообщения было бы только «Новое сообщение».
      if (event?.type != EventTypes.Encrypted || attempt >= 3) return event;
      Logs().w('Push event is not decrypted yet, attempt $attempt');
      trace.retries = attempt;
      await Future.delayed(const Duration(milliseconds: 1500));
    } catch (e) {
      final isNetwork =
          e is TimeoutException || e is IOException || e is http.ClientException;
      if (!isNetwork || attempt >= 3) rethrow;
      Logs().w('Unable to load push event, attempt $attempt', e);
      trace.retries = attempt;
      await Future.delayed(const Duration(seconds: 1));
    }
  }
}

/// Что сервер знает о звонке прямо сейчас.
class _ServerCall {
  /// Звонящий положил трубку.
  final bool ended;

  /// Ответили или отклонили на другом своём устройстве (ПК, браузер).
  final bool handledElsewhere;

  /// Ответили на этом телефоне.
  final bool joinedHere;

  final MatrixRtcCallIntent? intent;

  const _ServerCall({
    required this.ended,
    required this.handledElsewhere,
    required this.joinedHere,
    required this.intent,
  });
}

/// АлХиТех: спрашиваем сервер напрямую, а не ждём обновления чата: в фоне оно
/// могло не прийти, и телефон звонил по уже законченному звонку. Смотрим
/// только отметки, поставленные ради этого звонка, — забытые от прошлых
/// (чат закрылся посреди разговора) раньше сбивали проверку.
Future<_ServerCall> _askServerAboutCall(Event call, Room room) async {
  final client = room.client;
  final marks = (await client
          .getRoomState(room.id)
          .timeout(const Duration(seconds: 6)))
      .where((e) => e.type == MatrixRtcCallMember.eventType)
      .toList();
  final callAt = call.originServerTs;

  // Звонящий отмечается в звонке перед самым вызовом.
  final callerSince = callAt.subtract(const Duration(minutes: 2));
  final caller = marks.where(
    (e) =>
        e.senderId == call.senderId &&
        !CallDecline.isDecline(e) &&
        e.originServerTs.isAfter(callerSince),
  );
  final own = marks.where(
    (e) => e.senderId == client.userID && e.originServerTs.isAfter(callAt),
  );
  bool isHere(MatrixEvent e) =>
      e.stateKey?.contains('_${client.deviceID}_') == true;

  final intentName = caller
      .map((e) => e.content.tryGet<String>('m.call.intent'))
      .nonNulls
      .firstOrNull;
  return _ServerCall(
    // Нет ни одной отметки — значит, неизвестно, и мелодию не глушим.
    ended: caller.isNotEmpty && caller.every((e) => e.content.isEmpty),
    handledElsewhere: own.any((e) => !isHere(e)),
    joinedHere: own.any(
      (e) => isHere(e) && e.content.isNotEmpty && !CallDecline.isDecline(e),
    ),
    intent: MatrixRtcCallIntent.values.singleWhereOrNull(
      (i) => i.name == intentName,
    ),
  );
}

Future<void> _showMissedCall(CallKitParams params) async {
  try {
    await FlutterCallkitIncoming.showMissCallNotification(params);
  } catch (e) {
    Logs().w('Unable to show missed call', e);
  }
}

Future<void> _showIncomingCall(
  Event event,
  L10n l10n,
  DateTime receivedAt,
) async {
  // Чат мог только что проснуться: дожидаемся списка чатов, чтобы работать с
  // той же комнатой, которую обновляет сервер, а не с её временной копией.
  final client = event.room.client;
  try {
    await client.roomsLoading?.timeout(const Duration(seconds: 3));
  } catch (_) {}
  final room = client.getRoomById(event.room.id) ?? event.room;
  // АлХиТех: аудио или видео. Новые версии чата пишут это прямо в звонке;
  // от старых — берём из отметки звонящего «я в звонке», иначе любой
  // звонок показывался как видеозвонок.
  final intentStr = event.content.tryGet<String>('m.call.intent');
  final eventIntent = MatrixRtcCallIntent.values.singleWhereOrNull(
    (i) => i.name == intentStr,
  );
  final delay = receivedAt.difference(event.originServerTs);
  final timeout =
      event.tryParseRtcNotificationContent()?.lifetime ??
      RtcNotificationContent.defaultLifetime;
  final logId = CallLog.start({
    'dir': 'in',
    'room': room.id,
    'ring': event.eventId,
    'push': delay.inMilliseconds / 1000,
  });
  CallLog.setNetwork(logId);

  // Забытая отметка «я в звонке» от прошлого разговора: раз нам звонят, мы
  // точно не в звонке. С ней собеседники видели бы несуществующий звонок.
  if (room.ownMatrixRtcMembership != null) {
    room.leaveMatrixRtcCall().catchError((Object e) {
      Logs().w('Unable to clear the old call membership', e);
    });
  }

  MatrixRtcCallIntent? serverIntent;
  Future<CallKitParams> buildParams() => buildFluffyChatCallKitParams(
    room,
    l10n: l10n,
    intent:
        eventIntent ??
        serverIntent ??
        room.activeMatrixRtcCallIntent ??
        .video,
    timeout: timeout,
    ringId: event.eventId,
  );

  // Свежий звонок — звоним сразу, а не ждём ответа сервера: положил ли
  // звонящий трубку, проверяем уже во время мелодии. Если уведомление
  // опоздало (или часы телефона сбиты), сначала сверяемся с сервером.
  final isFresh = delay.abs() < const Duration(seconds: 10);
  if (eventIntent == null || !isFresh) {
    _ServerCall? state;
    try {
      state = await _askServerAboutCall(event, room);
      serverIntent = state.intent;
    } catch (e) {
      Logs().w('Unable to verify the call before ringing', e);
    }
    if (state?.handledElsewhere == true) {
      CallLog.set(logId, {'res': 'elsewhere'});
      return;
    }
    if (state?.ended ?? delay > timeout) {
      // Звонящий уже положил трубку. Не звоним, но о звонке говорим.
      Logs().i('Call has already ended. Do not ring.');
      CallLog.set(logId, {'res': 'late'});
      final params = await buildParams();
      await CallLog.rememberRoom(params.id, room);
      await _showMissedCall(params);
      return;
    }
  }

  final params = await buildParams();
  final timeoutDateTime = DateTime.now().add(timeout);
  await CallLog.rememberRoom(params.id, room);
  await FlutterCallkitIncoming.showCallkitIncoming(params);
  CallLog.set(logId, {
    'res': 'ringing',
    'show': DateTime.now().difference(receivedAt).inMilliseconds,
    'kind': params.type == 0 ? 'audio' : 'video',
  });

  // Что решил человек: принял, отклонил или не ответил.
  // «Принял» слежку не останавливает: пока чат открывается, звонящий ещё
  // может положить трубку.
  final settled = Completer<void>();
  var accepted = false;
  _watchCallButtons(params.id, timeoutDateTime).then((answer) {
    if (answer != null && !CallLog.endedByApp.contains(params.id)) {
      CallLog.set(logId, {'res': answer});
      if (answer == 'declined' && CallLog.listeners == 0) {
        // Чат был закрыт, и сообщить звонящему об отказе больше некому.
        CallDecline.send(room, ringId: event.eventId);
      }
    }
    accepted = answer == 'accepted';
    if (!accepted && !settled.isCompleted) settled.complete();
  });

  Future<void> endByApp(String result, {bool missed = false}) async {
    CallLog.endedByApp.add(params.id);
    if (!accepted) CallLog.set(logId, {'res': result});
    await FlutterCallkitIncoming.endCall(params.id);
    // Сам плагин экран звонка не закрывает — см. SystemState.kt.
    if (!accepted) await AndroidSystem.closeCallScreen();
    if (missed && !accepted) await _showMissedCall(params);
  }

  // АлХиТех: пока телефон звонит, каждые две секунды спрашиваем сервер, не
  // положил ли звонящий трубку. Ошибка связи мелодию не обрывает: завершаем,
  // только когда сервер точно ответил, что звонящий вышел.
  var syncing = false;
  while (DateTime.now().isBefore(timeoutDateTime) && !settled.isCompleted) {
    // Заодно обновляем сам чат, чтобы после «Принять» он знал о звонке.
    if (!syncing) {
      syncing = true;
      client.oneShotSync().whenComplete(() => syncing = false).ignore();
    }
    try {
      final state = await _askServerAboutCall(event, room);
      if (settled.isCompleted) break;
      if (state.joinedHere) {
        Logs().d('User has joined the call.');
        break;
      }
      if (state.handledElsewhere) {
        Logs().i('User has handled the call on a different device');
        await endByApp('elsewhere');
        break;
      }
      if (state.ended) {
        Logs().i('The other party has ended the call');
        await endByApp('cancelled', missed: true);
        break;
      }
    } catch (e) {
      Logs().w('Unable to check the call while ringing', e);
    }
    await Future.any([
      Future.delayed(const Duration(seconds: 2)),
      settled.future,
    ]);
  }
}

/// Следит за кнопками на экране звонка через список звонков плагина: он
/// обновляется и тогда, когда сам чат закрыт и событий не слушает.
/// Возвращает «accepted», «declined», «missed» или null, если неизвестно.
Future<String?> _watchCallButtons(String callId, DateTime timeoutAt) async {
  var seen = false;
  final giveUpAt = timeoutAt.add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(giveUpAt)) {
    await Future.delayed(const Duration(milliseconds: 700));
    try {
      final call = (await FlutterCallkitIncoming.activeCalls())
          .firstWhereOrNull((call) => call.id == callId);
      if (call == null) {
        if (!seen) continue;
        // Кнопку нажали или вышло время: по часам видно, что из двух.
        final timedOut = DateTime.now().isAfter(
          timeoutAt.subtract(const Duration(seconds: 2)),
        );
        return timedOut ? 'missed' : 'declined';
      }
      seen = true;
      if (call.isAccepted) return 'accepted';
    } catch (e) {
      Logs().w('Unable to read active calls', e);
    }
  }
  return seen ? 'missed' : null;
}

Future<void> cancelNotificationsOnSync(
  SyncUpdate syncUpdate,
  String clientName,
  String userId,
  L10n l10n,
  FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin,
) async {
  final newReadRoomIds =
      syncUpdate.rooms?.join?.entries
          .where(
            (entry) =>
                (entry.value.ephemeral?.any(
                      (event) =>
                          event.type == 'm.receipt' &&
                          event.content.values.any(
                            (value) =>
                                value is Map<String, Object?> &&
                                (value
                                            .tryGetMap<String, Object?>(
                                              'm.read',
                                            )
                                            ?.keys
                                            .contains(userId) ==
                                        true ||
                                    value
                                            .tryGetMap<String, Object?>(
                                              'm.read.private',
                                            )
                                            ?.keys
                                            .contains(userId) ==
                                        true),
                          ),
                    ) ??
                    false) &&
                entry.value.unreadNotifications?.notificationCount == 0,
          )
          .map((entry) => entry.key)
          .toSet() ??
      {};
  if (newReadRoomIds.isEmpty) return;

  List<ActiveNotification>? activeNotifications;

  for (final roomId in newReadRoomIds) {
    if (PlatformInfos.isMacOS || PlatformInfos.isIOS || PlatformInfos.isWeb) {
      activeNotifications ??= await flutterLocalNotificationsPlugin
          .getActiveNotifications();
      for (final notification in activeNotifications) {
        final payload = FluffyChatPushPayload.fromString(
          notification.payload ?? '',
        );
        if (payload.clientName != clientName || payload.roomId != roomId) {
          continue;
        }
        final id = notification.id;
        // TODO: notifications from NSE have no id. How to clean them up?
        if (id == null) continue;
        await flutterLocalNotificationsPlugin.cancel(id: id);
      }
      continue;
    }
    final id = '${clientName}_$roomId'.hashCode;
    await flutterLocalNotificationsPlugin.cancel(id: id);
  }

  if (PlatformInfos.isAndroid) {
    await updateSummaryNotification(
      clientName: clientName,
      flutterLocalNotificationsPlugin: flutterLocalNotificationsPlugin,
      l10n: l10n,
    );
  }
}
