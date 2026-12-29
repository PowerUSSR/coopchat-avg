// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:fluffychat/utils/call_decline.dart';
import 'package:fluffychat/utils/call_log.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/utils/device_report.dart';
import 'package:fluffychat/utils/error_reporter.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/call_keys_event_content.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call_member.dart';
import 'package:fluffychat/utils/notifications/call_kit_params.dart';
import 'package:fluffychat/utils/platform_infos.dart';
import 'package:fluffychat/utils/position_from_build_context.dart';
import 'package:fluffychat/utils/screen_share_limit.dart';
import 'package:fluffychat/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:fluffychat/widgets/future_loading_dialog.dart';
import 'package:fluffychat/widgets/matrix.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:just_audio/just_audio.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class CallViewModelState {
  lk.Room? room;
  lk.LocalVideoTrack? localVideoTrack;
  bool startWithAudio = true;
  bool isLoading = false;
  Object? error;
  String? focusedTrack;
}

class CallViewModel extends ValueNotifier<CallViewModelState> {
  final Room room;
  Timeline? timeline;
  final AudioPlayer _audioPlayer = AudioPlayer();
  DateTime? startTime;
  StreamSubscription? _onCallEncryptionKeysSub, _onCallMembersChanged;
  Timer? _resendCallMemberState;
  bool waitForOtherSide = false;
  String? callKitId;

  Set<String> _lastSharedParticipants = {};
  DateTime? _keyCreatedAt;
  Uint8List? _lastKey;

  lk.BaseKeyProvider? _keyProvider;

  CallViewModel({required this.room}) : super(CallViewModelState()) {
    _current = this;
    _init();
  }

  /// Звонок, который идёт сейчас.
  static CallViewModel? _current;

  /// Завершить идущий звонок, даже если экран погашен или чат свёрнут:
  /// сбросили кнопкой на руле, гарнитуре или в уведомлении.
  static Future<void> endActive(String roomId) async {
    final call = _current;
    if (call == null || call.room.id != roomId) return;
    await call._endWithoutScreen();
  }

  void setFocusedTrack(String trackId) {
    Logs().d('Set focus on', trackId);
    if (value.focusedTrack == trackId) {
      value.focusedTrack = null;
    } else {
      value.focusedTrack = trackId;
    }
    notifyListeners();
  }

  Future<void> _onCallEncryptionKeys(CallKeysEvent event) async {
    final callKeys = event.callKeysContent;
    final keyProvider = _keyProvider;
    if (keyProvider == null) {
      ErrorReporter(
        null,
        'Received a new key but the keyProvider is not ready yet!',
      ).onErrorCallback(Exception(), StackTrace.current);
      return;
    }
    final knownCallId = room.ownMatrixRtcMembership?.callId;
    if (callKeys.roomId != room.id ||
        (knownCallId != null && callKeys.session.callId != knownCallId)) {
      Logs().d('Received call key for wrong group call.');
      return;
    }

    await keyProvider.setRawKey(
      base64Decode(callKeys.keys.key),
      participantId: '${event.sender}:${callKeys.member.claimedDeviceId}',
      keyIndex: callKeys.keys.index,
    );
  }

  /// [waitForShare] false — не ждать, пока ключ уйдёт собеседнику: на
  /// медленной связи это лишние секунды до начала разговора.
  Future<void> _createKeyAndShare({bool waitForShare = true}) async {
    final liveKitRoom = value.room;
    if (liveKitRoom == null) return;

    final ownMemberId = '${room.client.userID}:${room.client.deviceID}';

    final currentParticipants =
        room
            .getActiveMatrixRtcMembers()
            .map((member) => member.membershipId)
            .whereType<String>()
            .toSet()
          ..remove(ownMemberId);

    if (setEquals(currentParticipants, _lastSharedParticipants) &&
        currentParticipants.isNotEmpty) {
      Logs().d(
        'Participant list has not changed. No need to share keys again!',
      );
      return;
    }

    var index = liveKitRoom.roomOptions.encryption!.keyProvider.getLatestIndex(
      ownMemberId,
    );

    final keyCreatedAt = _keyCreatedAt;
    final canJustForwardToNewUsers =
        keyCreatedAt != null &&
        DateTime.now().difference(keyCreatedAt).inSeconds < 15 &&
        _lastSharedParticipants.difference(currentParticipants).isEmpty;

    late final Uint8List key;
    if (_lastKey == null || !canJustForwardToNewUsers) {
      // Key generation
      final rng = Random.secure();
      key = Uint8List(16);
      key.setAll(0, Iterable.generate(key.length, (i) => rng.nextInt(256)));
      if (_lastKey != null) index = (index + 1) % 256;

      await liveKitRoom.roomOptions.encryption!.keyProvider.setRawKey(
        key,
        keyIndex: index,
        participantId: ownMemberId,
      );
      _keyCreatedAt = DateTime.now();
      _lastKey = key;
      if (_lastKey != null) {
        await liveKitRoom.e2eeManager?.setKeyIndex(
          index,
          participantIdentity: ownMemberId,
        );
      }
    } else {
      key = _lastKey!;
    }

    final forwardParticipants = canJustForwardToNewUsers
        ? currentParticipants.difference(_lastSharedParticipants)
        : currentParticipants;
    final deviceKeys = <DeviceKeys>[];
    for (final membershipId in forwardParticipants) {
      final membershipParts = membershipId.split(':');
      final deviceId = membershipParts.removeLast();
      final userId = membershipParts.join(':');
      final keys = room.client.userDeviceKeys[userId]?.deviceKeys[deviceId];
      if (keys == null) {
        Logs().w('No device keys found for $membershipId');
        continue;
      }
      deviceKeys.add(keys);
    }

    _lastSharedParticipants = currentParticipants;
    final sharing = _shareKey(key, index, ownMemberId, deviceKeys);
    if (waitForShare) await sharing;
  }

  /// Отправить ключ разговора собеседнику. Без ключа он нас не услышит,
  /// поэтому при обрыве связи пробуем ещё раз.
  Future<void> _shareKey(
    Uint8List key,
    int index,
    String memberId,
    List<DeviceKeys> deviceKeys,
  ) async {
    for (var attempt = 1; attempt <= 4 && !_closed; attempt++) {
      try {
        await room.shareMatrixRtcCallKey(
          key: key,
          index: index,
          memberId: memberId,
          deviceKeys: deviceKeys,
        );
        return;
      } catch (e, s) {
        Logs().w('Unable to share the call key, attempt $attempt', e, s);
        if (attempt == 4) DeviceReport.logError('callKey', e);
        await Future.delayed(Duration(seconds: attempt));
      }
    }
  }

  Future<void> _init() async {
    _onCallEncryptionKeysSub = room.client.onCallEncryptionKeys.listen(
      _onCallEncryptionKeys,
    );

    await _safeWakelock(true);
    _loadCallUsers();
    await lk.LiveKitClient.initialize();

    // kHKDF matches the key derivation used by element-web's LiveKit JS SDK
    final keyProviderOptions = rtc.KeyProviderOptions(
      sharedKey: false,
      ratchetSalt: Uint8List.fromList('LKFrameEncryptionKey'.codeUnits),
      ratchetWindowSize: 0,
      discardFrameWhenCryptorNotReady: true,
      keyDerivationAlgorithm: rtc.KeyDerivationAlgorithm.kHKDF,
      keyRingSize: 255,
    );
    final nativeKeyProvider = await rtc.frameCryptorFactory
        .createDefaultKeyProvider(keyProviderOptions);
    final baseKeyProvider = _keyProvider = lk.BaseKeyProvider(
      nativeKeyProvider,
      keyProviderOptions,
    );

    final liveKitRoom = value.room = lk.Room(
      roomOptions: lk.RoomOptions(
        adaptiveStream: true,
        dynacast: true,
        defaultAudioCaptureOptions: lk.AudioCaptureOptions(
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
          highPassFilter: true,
        ),
        defaultScreenShareCaptureOptions: lk.ScreenShareCaptureOptions(
          useiOSBroadcastExtension: PlatformInfos.isIOS,
        ),
        // АлХиТех: громкую связь выбираем сами (голос — к уху, видео — динамик),
        // иначе LiveKit при подключении всегда включал динамик.
        defaultAudioOutputOptions: const lk.AudioOutputOptions(),
        encryption: lk.E2EEOptions(keyProvider: baseKeyProvider),
      ),
    );

    liveKitRoom.events.on<lk.ParticipantConnectedEvent>((event) async {
      if (event.participant.identity ==
          liveKitRoom.localParticipant?.identity) {
        return;
      }
      _loadCallUsers();
      _sawOtherSide = true;
      _aloneTimer?.cancel();
      if (waitForOtherSide) {
        waitForOtherSide = false;
        _slowAnswerTimer?.cancel();
        _noAnswerTimer?.cancel();
        // Через сколько ответили: от нажатия «Позвонить».
        _log({'res': 'answered', 'wait': _callWatch.elapsedMilliseconds});
        await _audioPlayer.stop();
        final callKitId = this.callKitId;
        if (callKitId != null) {
          await FlutterCallkitIncoming.setCallConnected(callKitId);
          _applyVideoSpeaker();
        }
        _watchAudioRoute();
      }
      _playJoinSound();
    });

    liveKitRoom.events.on<lk.ParticipantDisconnectedEvent>((event) {
      _playLeaveSound();
      // АлХиТех: в звонке один на один собеседник положил трубку —
      // завершаем звонок и у нас. В групповых звонках разговор продолжается.
      if (_isOneToOne && liveKitRoom.remoteParticipants.isEmpty) {
        Future.delayed(const Duration(milliseconds: 800), () {
          if (value.room == liveKitRoom &&
              liveKitRoom.remoteParticipants.isEmpty) {
            _requestClose();
          }
        });
      }
    });

    liveKitRoom.events.on<lk.TrackE2EEStateEvent>((event) {
      if (event.state == .kOk || event.state == .kNew) {
        Logs().i(
          'E2EE event from ${event.participant} (${event.publication})',
          event.state,
        );
        return;
      }
      if (event.state == .kMissingKey) {
        Logs().d('Waiting for call key...', event);
        return;
      }
      Logs().e('LiveKit E2EE Error', event);
    });

    _watchConnection(liveKitRoom);
    liveKitRoom.addListener(notifyListeners);
    liveKitRoom.addListener(_updateProximity);

    if (room.isDirectChat && room.hasActiveMatrixRtcCall) {
      // АлХиТех: «Без видео» в окне входящего видеозвонка.
      _answerVoiceOnly =
          requestedMatrixRtcCallIntent == MatrixRtcCallIntent.voice;
      requestedMatrixRtcCallIntent = null;
      await connect();
    } else {
      value.localVideoTrack = await _tryCreateCameraTrack();
      final requestedIntent = requestedMatrixRtcCallIntent;
      requestedMatrixRtcCallIntent = null;
      if (room.getActiveMatrixRtcMembers().firstOrNull?.callIntent == .voice ||
          requestedIntent == MatrixRtcCallIntent.voice) {
        value.localVideoTrack?.mute();
      }
      value.localVideoTrack?.addListener(notifyListeners);
      notifyListeners();
    }
  }

  Future<void> togglePreviewCamera() async {
    final track = value.localVideoTrack;
    if (track == null) return;
    if (!track.muted) {
      await track.mute();
      return;
    }
    track.removeListener(notifyListeners);
    await track.stop();
    value.localVideoTrack = await _tryCreateCameraTrack();
    value.localVideoTrack?.addListener(notifyListeners);

    notifyListeners();
  }

  void togglePreviewMic() {
    value.startWithAudio = !value.startWithAudio;
    notifyListeners();
  }

  bool participantRaisedHand(String matrixId) {
    final timeline = this.timeline;
    if (timeline == null) return false;
    return room.participantRaisedHandInMatrixRtcCall(matrixId, timeline);
  }

  Future<void> _onNewTimelineEvent(int i) async {
    final event = timeline?.events[i];
    if (event == null) return;
    switch (event.type) {
      case 'io.element.call.reaction':
        Logs().d(
          'Call reactions are not yet handled',
          event.content.tryGet<String>('emoji'),
        );
        // TODO: handle reaction
        break;
      case EventTypes.Reaction:
        final reactedEvent = await timeline!.getEventById(
          event.relationshipEventId!,
        );
        if (reactedEvent != null &&
            reactedEvent.type == MatrixRtcCallMember.eventType &&
            event.senderId == reactedEvent.senderId &&
            event.content
                    .tryGetMap<String, Object?>('m.relates_to')
                    ?.tryGet<String>('key') ==
                '🖐️') {
          Logs().d('User raised hand!');
          _playRaiseHandSound();
          notifyListeners();
        }
        break;
      case EventTypes.Redaction:
        notifyListeners();
        break;
    }
  }

  /// Returns null when no camera is available, so calls still work audio-only.
  Future<lk.LocalVideoTrack?> _tryCreateCameraTrack() async {
    try {
      return await lk.LocalVideoTrack.createCameraTrack();
    } on lk.TrackCreateException catch (e) {
      Logs().w('Unable to create camera track', e);
      return null;
    }
  }

  bool _answerVoiceOnly = false;

  /// АлХиТех: собеседник в звонке один на один положил трубку.
  /// Страница звонка, увидев это, закрывает звонок и у нас.
  bool remoteHungUp = false;

  /// Собеседник отклонил звонок (до ответа).
  bool remoteDeclined = false;
  StreamSubscription? _declineSub;

  /// Собеседник не взял трубку, пока звонил его телефон.
  bool remoteNoAnswer = false;
  Timer? _noAnswerTimer;

  /// Запись в журнале звонков для технического отчёта.
  String? _logId;
  int _reconnects = 0;
  int _worstQuality = 9;
  bool _soundLogged = false;
  final _callWatch = Stopwatch();

  void _log(Map<String, Object?> data) => CallLog.set(_logId, data);

  /// Что происходит со связью во время звонка: обрывы, плохое качество,
  /// через сколько пошёл звук собеседника.
  void _watchConnection(lk.Room liveKitRoom) {
    liveKitRoom.events.on<lk.RoomReconnectingEvent>((_) {
      _log({'rec': ++_reconnects});
    });
    liveKitRoom.events.on<lk.RoomResumingEvent>((_) {
      _log({'rec': ++_reconnects});
    });
    liveKitRoom.events.on<lk.RoomDisconnectedEvent>((event) {
      final reason = event.reason;
      if (_closed || reason == null || reason == .clientInitiated) return;
      _log({'drop': reason.name});
    });
    liveKitRoom.events.on<lk.ParticipantConnectionQualityUpdatedEvent>((event) {
      if (event.participant is! lk.LocalParticipant) return;
      final quality = event.connectionQuality;
      if (quality == .unknown || quality.index >= _worstQuality) return;
      _worstQuality = quality.index;
      _log({'q': quality.name});
    });
    liveKitRoom.events.on<lk.TrackSubscribedEvent>((event) {
      if (_soundLogged || event.track is! lk.RemoteAudioTrack) return;
      _soundLogged = true;
      _log({'sound': _callWatch.elapsedMilliseconds});
    });
  }

  /// Не отвечают дольше минуты — заканчиваем сами, как обычный телефон.
  /// Если собеседник как раз принял и соединяется, даём ему ещё время.
  void _startNoAnswerTimer([Duration delay = const Duration(seconds: 70)]) {
    _noAnswerTimer?.cancel();
    _noAnswerTimer = Timer(delay, () {
      if (!waitForOtherSide || _closed) return;
      if (delay.inSeconds > 30 && room.getActiveMatrixRtcMembers().length > 1) {
        _startNoAnswerTimer(const Duration(seconds: 25));
        return;
      }
      waitForOtherSide = false;
      remoteNoAnswer = true;
      _log({'res': 'noanswer'});
      _requestClose();
    });
  }

  // ---------- Медленная связь: один уже ответил, второй ещё соединяется ----

  /// Мы отвечаем на звонок (а не звоним сами).
  bool _answering = false;

  /// Собеседник хотя бы раз появился в разговоре.
  bool _sawOtherSide = false;
  Timer? _aloneTimer;
  Timer? _slowAnswerTimer;

  /// Мы ответили, а звонивший за это время уже положил трубку.
  bool callerLeft = false;

  /// Собеседник снял трубку, но соединение долгое: пора сказать об этом,
  /// чтобы звонящий не сбросил раньше времени.
  bool showSlowAnswer = false;

  /// По данным сервера собеседник сейчас в этом звонке.
  bool get _otherSideInCall => room.getActiveMatrixRtcMembers().any(
    (member) => member.senderId != room.client.userID,
  );

  /// Звоним мы, и собеседник уже снял трубку, но разговор ещё не начался.
  bool get otherSideConnecting => waitForOtherSide && _otherSideInCall;

  void _onOtherSideChanged() {
    if (_closed) return;
    if (_answering && !_sawOtherSide && !_otherSideInCall) {
      _callerHasLeft();
      return;
    }
    if (otherSideConnecting && _slowAnswerTimer == null) {
      // Гудки больше не нужны: трубку уже сняли.
      _audioPlayer.stop();
      _log({'picked': _callWatch.elapsedMilliseconds});
      _slowAnswerTimer = Timer(const Duration(seconds: 3), () {
        if (_closed || !otherSideConnecting) return;
        showSlowAnswer = true;
        notifyListeners();
      });
    }
  }

  /// Ответили, а в разговоре никого. Раньше так можно было сидеть
  /// в пустом звонке сколько угодно.
  void _watchAlone() {
    if (!_answering || _sawOtherSide || _closed) return;
    final since = DateTime.now();
    _aloneTimer?.cancel();
    _aloneTimer = Timer.periodic(const Duration(seconds: 3), (timer) {
      if (value.room?.remoteParticipants.isNotEmpty == true) {
        _sawOtherSide = true;
      }
      if (_closed || _sawOtherSide) {
        timer.cancel();
        return;
      }
      // Звонивший числится в звонке — значит, тоже соединяется, ждём.
      final waited = DateTime.now().difference(since).inSeconds;
      if (!_otherSideInCall || waited >= 45) _callerHasLeft();
    });
  }

  void _callerHasLeft() {
    if (_closed || callerLeft) return;
    _aloneTimer?.cancel();
    callerLeft = true;
    _log({'res': 'callerleft'});
    _requestClose();
  }

  /// Звонок один на один: личный чат или комната ровно из двух человек.
  bool get _isOneToOne =>
      room.isDirectChat ||
      (room.summary.mJoinedMemberCount ?? 0) + (room.summary.mInvitedMemberCount ?? 0) <= 2;

  /// АлХиТех: подгрузить имена и аватарки участников звонка с сервера,
  /// иначе на плитках вместо фото только буква.
  Future<void> _loadCallUsers() async {
    final ids = <String>{
      room.client.userID!,
      for (final m in room.getActiveMatrixRtcMembers())
        if (m.senderId != null) m.senderId!,
      if (room.directChatMatrixID != null) room.directChatMatrixID!,
    };
    var changed = false;
    for (final id in ids) {
      if (room.unsafeGetUserFromMemoryOrFallback(id).avatarUrl != null) continue;
      try {
        await room.requestUser(id, ignoreErrors: true);
        changed = true;
      } catch (_) {}
    }
    if (changed) notifyListeners();
  }

  Future<void> connect() async {
    final connectWatch = Stopwatch()..start();
    try {
      value.isLoading = true;
      notifyListeners();
      final playWaitingSound =
          !room.hasActiveMatrixRtcCall && room.isDirectChat;
      _answering = _isOneToOne && _otherSideInCall;

      final intent =
          room.getActiveMatrixRtcMembers().firstOrNull?.callIntent ??
          (value.localVideoTrack?.muted == false ? .video : .voice);
      if (PlatformInfos.isMobile) {
        await lk.AudioManager.instance.setSpeakerOutputPreferred(
          intent == .video,
          // АлХиТех: не принудительно, иначе видеозвонок в машине шёл через
          // динамик телефона, а не через Bluetooth.
        );
      }

      // АлХиТех: запись для технического отчёта.
      _callWatch
        ..reset()
        ..start();
      final kind = {
        'kind': intent == .video ? 'video' : 'audio',
        if (!_isOneToOne) 'group': true,
      };
      if (room.hasActiveMatrixRtcCall) {
        _logId = await CallLog.answer(room.id, kind);
      } else {
        _logId = CallLog.start({'dir': 'out', ...kind});
      }
      CallLog.setNetwork(_logId!);

      timeline = await room.getTimeline(onInsert: _onNewTimelineEvent);
      _joinSent = true;
      final credentials = await room.joinMatrixRtcCall(intent: intent);
      if (playWaitingSound) _log({'ring': CallLog.lastSentRingId});
      // АлХиТех: трубку положили, пока звонок ещё создавался. Запись
      // «я в звонке» уже ушла на сервер — убираем её, иначе у собеседника
      // продолжает звонить телефон.
      if (_closed) {
        await _leaveQuietly();
        return;
      }
      _onCallMembersChanged = room.client.onSync.stream
          .where(
            (syncUpdate) => [
              ...?syncUpdate.rooms?.join?[room.id]?.timeline?.events,
              ...?syncUpdate.rooms?.join?[room.id]?.state,
            ].any((event) => event.type == MatrixRtcCallMember.eventType),
          )
          .listen((_) {
            notifyListeners();
            _createKeyAndShare();
            _onOtherSideChanged();
          });
      await _createKeyAndShare(waitForShare: false);

      final startWithVideo =
          !_answerVoiceOnly &&
          !(value.localVideoTrack?.muted ?? intent == .voice);
      final startWithAudio = value.startWithAudio;
      await value.localVideoTrack?.stop();
      await value.localVideoTrack?.dispose();
      value.localVideoTrack = null;
      final liveKitRoom = value.room;
      // Call was hung up while we were connecting.
      if (liveKitRoom == null || _closed) {
        await _leaveQuietly();
        return;
      }
      await liveKitRoom.connect(
        credentials.url,
        credentials.jwt,
        fastConnectOptions: lk.FastConnectOptions(
          microphone: lk.TrackOption(
            track: startWithAudio ? await lk.LocalAudioTrack.create() : null,
          ),
          camera: lk.TrackOption(
            track: startWithVideo ? await _tryCreateCameraTrack() : null,
          ),
        ),
      );

      if (_closed) {
        await _leaveQuietly();
        return;
      }
      _resendCallMemberState?.cancel();
      _resendCallMemberState = Timer.periodic(const Duration(hours: 1), (_) {
        final ownMembership = room.ownMatrixRtcMembership;
        if (ownMembership == null) {
          _resendCallMemberState?.cancel();
          return;
        }
        room.setMatrixRtcMembershipState(
          ownMembership.fociPreferred,
          intent: intent,
        );
      });
      startTime = DateTime.now();

      if (PlatformInfos.isMobile) {
        final activeCalls = await FlutterCallkitIncoming.activeCalls();
        callKitId = activeCalls
            .firstWhereOrNull(
              (call) =>
                  call.extra?['roomId'] == room.id &&
                  call.extra?['clientName'] == room.client.clientName,
            )
            ?.id;
        if (callKitId == null) {
          final params = await buildFluffyChatCallKitParams(
            room,
            intent: intent,
          );
          await FlutterCallkitIncoming.startCall(params);
          callKitId = params.id;
        }
      }
      // Собеседник мог уже быть в звонке — тогда гудки не нужны.
      if (playWaitingSound && liveKitRoom.remoteParticipants.isEmpty) {
        waitForOtherSide = true;
        _log({'res': 'calling', 'conn': connectWatch.elapsedMilliseconds});
        _startNoAnswerTimer();
        _playWaitingSound();
        _onOtherSideChanged();
        // АлХиТех: собеседник нажал «Отклонить» — завершаем звонок сразу.
        _declineSub ??= CallDecline.onDeclined(room).listen((_) {
          if (!waitForOtherSide) return;
          waitForOtherSide = false;
          remoteDeclined = true;
          _noAnswerTimer?.cancel();
          _log({'res': 'declined'});
          _requestClose();
        });
      } else {
        _log({'res': 'answered', 'conn': connectWatch.elapsedMilliseconds});
        final callKitId = this.callKitId;
        if (callKitId != null) {
          await FlutterCallkitIncoming.setCallConnected(callKitId);
          _applyVideoSpeaker();
        }
        _watchAudioRoute();
        _playJoinSound();
        if (liveKitRoom.remoteParticipants.isNotEmpty) _sawOtherSide = true;
        _watchAlone();
      }

      notifyListeners();
      // АлХиТех: сколько заняло соединение звонка (для технического отчёта).
      DeviceReport.logMetric('callConnectMs', connectWatch.elapsedMilliseconds);
    } catch (e, s) {
      if (_closed) {
        // Трубку положили во время соединения — это не ошибка. Только убрать
        // с сервера отметку «я в звонке», чтобы у собеседника не звонило.
        Logs().i('Call was closed while connecting', e);
        await _leaveQuietly();
        return;
      }
      Logs().e('Error while connecting', e, s);
      final text = e.toString();
      await CallLog.set(_logId, {
        'res': 'failed',
        'err': text.length > 120 ? text.substring(0, 120) : text,
      });
      DeviceReport.logError('call', e, client: room.client);
      value.error = e;
      // Camera or microphone permission denied by the user.
      if (e is String && e.contains('NotAllowedError')) return;
      ErrorReporter(null, 'Unable to connect').onErrorCallback(e, s);
    } finally {
      value.isLoading = false;
      notifyListeners();
    }
  }

  /// Отметка «я в звонке» отправлена на сервер. Полагаться только на ответ
  /// сервера нельзя: при быстром сбросе он ещё не пришёл, и отметка оставалась
  /// висеть, а у собеседника продолжал звонить телефон.
  bool _joinSent = false;
  bool _left = false;

  /// Сказать серверу «я положил трубку». Если связь моргнула — ещё раз.
  Future<void> _leaveQuietly() async {
    if (!_joinSent && room.ownMatrixRtcMembership == null) return;
    try {
      await room.leaveMatrixRtcCall().timeout(const Duration(seconds: 8));
      return;
    } catch (e, s) {
      Logs().w('Unable to leave the call, will retry', e, s);
    }
    // Связь пропала именно сейчас. Экран не задерживаем, а повторяем в фоне:
    // без этой отметки собеседник до четырёх часов видел бы нас в звонке.
    _retryLeave(room).ignore();
  }

  static Future<void> _retryLeave(Room room) async {
    for (var attempt = 1; attempt <= 10; attempt++) {
      await Future.delayed(Duration(seconds: attempt * 3));
      // Уже начали новый звонок в этом чате — его отметку не трогаем.
      if (_current?.room.id == room.id && _current?._closed == false) return;
      try {
        await room.leaveMatrixRtcCall().timeout(const Duration(seconds: 15));
        return;
      } catch (e, s) {
        Logs().w('Unable to leave the call, retry $attempt', e, s);
      }
    }
  }

  bool _endedWithoutScreen = false;

  /// Разговор окончен не нами. Обычно звонок закрывает экран, но на
  /// заблокированном телефоне и в свёрнутом чате экран не рисуется, и раньше
  /// телефон так и оставался «в звонке». Тогда завершаем без него.
  void _requestClose() {
    if (_closed) return;
    remoteHungUp = true;
    notifyListeners();
    Future.delayed(const Duration(milliseconds: 1200), _endWithoutScreen);
  }

  Future<void> _endWithoutScreen() async {
    if (_closed) return;
    if (waitForOtherSide && !remoteHungUp) _log({'res': 'cancelled'});
    _endedWithoutScreen = true;
    _closed = true;
    _noAnswerTimer?.cancel();
    _routeTimer?.cancel();
    _aloneTimer?.cancel();
    _slowAnswerTimer?.cancel();
    _resendCallMemberState?.cancel();
    _proximityOn = false;
    AndroidSystem.setProximity(false);
    _audioPlayer.stop().ignore();
    room.forgetEndedCall();
    _left = true;
    final leaving = _leaveQuietly();
    final callKitId = this.callKitId;
    if (callKitId != null) {
      FlutterCallkitIncoming.endCall(callKitId).ignore();
    }
    final liveKitRoom = value.room;
    if (liveKitRoom != null) {
      liveKitRoom.removeListener(notifyListeners);
      liveKitRoom.removeListener(_updateProximity);
      try {
        // Микрофон выключаем сразу, не дожидаясь экрана.
        await liveKitRoom.disconnect().timeout(const Duration(seconds: 8));
      } catch (e, s) {
        Logs().w('Unable to disconnect the call', e, s);
      }
    }
    await leaving;
  }

  Future<void> close(BuildContext context) async {
    if (_endedWithoutScreen) {
      Matrix.of(context).activeCallRoomId.value = null;
      return;
    }
    room.forgetEndedCall();
    _noAnswerTimer?.cancel();
    // Положили трубку, не дождавшись ответа.
    if (waitForOtherSide) _log({'res': 'cancelled'});
    _closed = true;
    _routeTimer?.cancel();
    _aloneTimer?.cancel();
    _slowAnswerTimer?.cancel();
    _proximityOn = false;
    AndroidSystem.setProximity(false);
    _playLeaveSound();
    // АлХиТех: первым делом — «положил трубку», чтобы у собеседника сразу
    // перестал звонить телефон. Отключение от разговора может занять секунды.
    _left = true;
    final leaving = _leaveQuietly();
    final liveKitRoom = value.room;
    if (liveKitRoom != null) {
      liveKitRoom.removeListener(notifyListeners);
      await showFutureLoadingDialog(
        context: context,
        future: () async {
          if (liveKitRoom.connectionState != lk.ConnectionState.disconnected) {
            await liveKitRoom.disconnect();
          }
          await liveKitRoom.dispose();
          value.room = null;
          await leaving;
        },
      );
    }
    if (context.mounted) {
      Matrix.of(context).activeCallRoomId.value = null;
    }
  }

  @override
  void dispose() {
    if (identical(_current, this)) _current = null;
    if (!_closed) room.forgetEndedCall();
    _closed = true;
    _routeTimer?.cancel();
    _aloneTimer?.cancel();
    _slowAnswerTimer?.cancel();
    _proximityOn = false;
    AndroidSystem.setProximity(false);
    _onCallEncryptionKeysSub?.cancel();
    _onCallMembersChanged?.cancel();
    _declineSub?.cancel();
    _noAnswerTimer?.cancel();
    _resendCallMemberState?.cancel();
    timeline?.cancelSubscriptions();
    value.localVideoTrack?.dispose();
    final callKitId = this.callKitId;
    if (callKitId != null) {
      FlutterCallkitIncoming.endCall(callKitId);
    }
    final liveKitRoom = value.room;
    if (liveKitRoom != null) {
      liveKitRoom.removeListener(notifyListeners);
      if (liveKitRoom.connectionState != lk.ConnectionState.disconnected) {
        liveKitRoom.disconnect();
      }
      liveKitRoom.dispose();
    }
    // Если экран звонка закрылся не кнопкой, отметку убираем здесь.
    if (!_left) _leaveQuietly();
    _audioPlayer.dispose();
    _safeWakelock(false);
    super.dispose();
  }

  Future<void> _playSoundIndex(
    AudioSource audioSource, {
    LoopMode loopMode = .off,
  }) async {
    if (_audioPlayer.playing) await _audioPlayer.stop();
    await _audioPlayer.setAudioSource(audioSource);
    if (_audioPlayer.loopMode != loopMode) {
      await _audioPlayer.setLoopMode(loopMode);
    }
    try {
      await _audioPlayer.play();
    } catch (e) {
      Logs().w('Unable to start audio player. Try again...', e);
      await Future.delayed(const Duration(milliseconds: 300));
      await _audioPlayer.play();
    }
  }

  final _joinSource = AudioSource.asset('assets/sounds/call_join.mp3');
  final _leaveSource = AudioSource.asset('assets/sounds/call_leave.mp3');
  final _raiseHandSource = AudioSource.asset(
    'assets/sounds/call_attention.mp3',
  );
  final _waitSource = AudioSource.asset('assets/sounds/call_wait.mp3');

  Future<void> _playJoinSound() => _playSoundIndex(_joinSource);

  Future<void> _playLeaveSound([_]) => _playSoundIndex(_leaveSource);

  Future<void> _playRaiseHandSound() => _playSoundIndex(_raiseHandSource);

  Future<void> _playWaitingSound() =>
      _playSoundIndex(_waitSource, loopMode: .all);

  Future<lk.MediaDevice?> _selectMediaDevice(
    BuildContext context,
    List<lk.MediaDevice> devices,
    String? activeDeviceId,
  ) async {
    if (!context.mounted) return null;
    return await showMenu<lk.MediaDevice>(
      context: context,
      position: context.position,
      items: devices.isEmpty
          ? [
              PopupMenuItem(
                enabled: false,
                child: Text(L10n.of(context).noDevicesFound),
              ),
            ]
          : devices
                .map(
                  (device) => PopupMenuItem(
                    value: device,
                    child: Row(
                      mainAxisSize: .min,
                      spacing: 12,
                      children: [
                        Icon(
                          device.deviceId == activeDeviceId
                              ? Icons.check_circle_outlined
                              : Icons.circle_outlined,
                        ),
                        Expanded(
                          child: Text(
                            device.label,
                            maxLines: 1,
                            overflow: .ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
                .toList(),
    );
  }

  Future<void> selectCamera(BuildContext context) async {
    final devices = await lk.Hardware.instance.videoInputs();
    if (!context.mounted) return;
    final source = await _selectMediaDevice(
      context,
      devices,
      value.room?.selectedVideoInputDeviceId,
    );
    if (source == null) return;
    await value.room?.setVideoInputDevice(source);
  }

  Future<void> selectMicrophone(BuildContext context) async {
    final devices = await lk.Hardware.instance.audioInputs();
    if (!context.mounted) return;
    final source = await _selectMediaDevice(
      context,
      devices,
      value.room?.selectedAudioInputDeviceId,
    );
    if (source == null) return;
    await value.room?.setAudioInputDevice(source);
  }

  /// АлХиТех: показ экрана с ограничением мест на весь сервер.
  Future<void> toggleScreenShare(BuildContext context) async {
    final liveKitRoom = value.room;
    final local = liveKitRoom?.localParticipant;
    if (liveKitRoom == null || local == null) return;
    final sharing = local.isScreenShareEnabled();
    if (!sharing) {
      final group = liveKitRoom.remoteParticipants.length + 1 >= 3;
      final slot = await ScreenShareLimit.request(room.client, group: group);
      if (!slot.allowed) {
        if (!context.mounted) return;
        await showOkAlertDialog(
          context: context,
          title: 'Все места для показа экрана заняты',
          message: group
              ? 'Сейчас в групповых звонках уже показывают экран '
                    '${slot.active} из ${slot.limit}. Подождите, пока кто-то '
                    'закончит показ, и попробуйте снова.'
              : 'Сейчас в звонках один на один уже показывают экран '
                    '${slot.active} из ${slot.limit}. Подождите, пока кто-то '
                    'закончит показ, и попробуйте снова.',
          okLabel: 'Понятно',
        );
        return;
      }
    }
    await local.setScreenShareEnabled(!sharing);
    notifyListeners();
  }

  // ---------- Bluetooth: машина, гарнитура ----------

  Timer? _routeTimer;
  CallAudioRoute? _route;
  bool _selectingRoute = false;

  /// Куда идёт звук на самом деле. null — не Android или разговор не начался.
  CallAudioRoute? get audioRoute => _route;

  /// Подключена машина или гарнитура: вместо простой кнопки «Динамик»
  /// показываем выбор из трёх.
  bool bluetoothAvailable = false;

  /// АлХиТех: разговор начался. Если подключён Bluetooth — говорим через него,
  /// и дальше следим: сел в машину посреди разговора — переводим на машину.
  void _watchAudioRoute() {
    if (!PlatformInfos.isAndroid || _routeTimer != null || _closed) return;
    var logged = 0;
    var busy = false;
    var leftWatch = false;
    Future<void> check() async {
      if (busy || _selectingRoute || _closed) return;
      busy = true;
      try {
        final now = await AndroidSystem.audioRoutes(callId: callKitId);
        if (now == null || _selectingRoute || _closed) return;
        final appeared = now.bluetooth && !bluetoothAvailable;
        final gone = !now.bluetooth && bluetoothAvailable;
        final camera =
            value.room?.localParticipant?.isCameraEnabled() == true;
        final changed =
            now.route != _route || now.bluetooth != bluetoothAvailable;
        _route = now.route;
        bluetoothAvailable = now.bluetooth;
        if (appeared) {
          if (now.route != CallAudioRoute.bluetooth) {
            await selectAudioRoute(CallAudioRoute.bluetooth);
          } else {
            _speakerOverride = false;
          }
        } else if (gone && camera && now.route == CallAudioRoute.phone) {
          // Вышел из машины посреди видеозвонка: телефон перед глазами,
          // поэтому громкая связь, а не динамик у уха.
          await selectAudioRoute(CallAudioRoute.speaker);
        } else if (now.onlyWatch &&
            !leftWatch &&
            now.route == CallAudioRoute.bluetooth) {
          leftWatch = true;
          await selectAudioRoute(
            isSpeakerOn ? CallAudioRoute.speaker : CallAudioRoute.phone,
          );
        }
        if (changed) {
          _updateProximity();
          notifyListeners();
        }
        // Для технического отчёта: через что шёл разговор. Без имён устройств.
        logged++;
        if (logged == 2 || changed) {
          _log({'route': _route?.name, if (bluetoothAvailable) 'bt': true});
        }
      } finally {
        busy = false;
      }
    }

    // Даём системе отметить вызов как активный.
    Future.delayed(const Duration(milliseconds: 800), check);
    _routeTimer = Timer.periodic(const Duration(seconds: 3), (_) => check());
  }

  /// Перевести разговор на телефон, громкую связь или Bluetooth.
  Future<void> selectAudioRoute(CallAudioRoute route) async {
    _selectingRoute = true;
    try {
      await _applyAudioRoute(route);
    } finally {
      _selectingRoute = false;
    }
  }

  Future<void> _applyAudioRoute(CallAudioRoute route) async {
    final speaker = route == CallAudioRoute.speaker;
    _speakerOverride = speaker;
    _route = route;
    notifyListeners();
    await lk.AudioManager.instance.setSpeakerOutputPreferred(
      speaker,
      force: speaker,
    );
    Future<bool?> apply() => speaker
        ? AndroidSystem.setSpeaker(true, callId: callKitId)
        : AndroidSystem.setAudioRoute(route, callId: callKitId);
    var applied = await apply();
    // Соединение с машиной открывается секунду-две. Библиотека звонка может
    // перехватить звук уже после нас — тогда просим ещё раз.
    var actual = _route;
    for (var attempt = 0; attempt < 2; attempt++) {
      await Future.delayed(const Duration(milliseconds: 1200));
      if (_closed) return;
      actual = (await AndroidSystem.audioRoutes(callId: callKitId))?.route;
      // Пока ждали, выбрали другое.
      if (_route != route || actual == route) break;
      if (attempt == 0) applied = await apply();
    }
    if (_closed || _route != route) return;
    if (actual != null && actual != route) {
      DeviceReport.logError(
        'audioRoute',
        'Просили ${route.name}, звук идёт в ${actual.name}',
      );
      _route = actual;
      if (speaker) _speakerOverride = false;
    }
    DeviceReport.logAudio({
      ...await AndroidSystem.audioState(callId: callKitId),
      'wanted': switch (route) {
        CallAudioRoute.speaker => 'громкий динамик',
        CallAudioRoute.bluetooth => 'Bluetooth',
        CallAudioRoute.phone => 'динамик у уха',
      },
      'applied': applied,
    });
    _updateProximity();
    notifyListeners();
  }

  /// Нажали кнопку звука. Подключён Bluetooth — даём выбрать, иначе просто
  /// включаем и выключаем громкую связь, как раньше.
  Future<void> onAudioButton(BuildContext context) async {
    if (!bluetoothAvailable) return toggleSpeaker();
    final current = _route;
    final picked = await showMenu<CallAudioRoute>(
      context: context,
      position: context.position,
      items: [
        for (final (route, icon, label) in const [
          (CallAudioRoute.bluetooth, Icons.bluetooth_audio, 'Bluetooth'),
          (CallAudioRoute.phone, Icons.phone_in_talk_outlined, 'Телефон'),
          (CallAudioRoute.speaker, Icons.volume_up, 'Громкая связь'),
        ])
          PopupMenuItem(
            value: route,
            child: Row(
              mainAxisSize: .min,
              spacing: 12,
              children: [
                Icon(icon),
                Text(label),
                if (route == current) const Icon(Icons.check, size: 18),
              ],
            ),
          ),
      ],
    );
    if (picked == null || picked == _route || _closed) return;
    await selectAudioRoute(picked);
  }

  /// АлХиТех: кнопка «Динамик» как в WhatsApp.
  bool? _speakerOverride;

  bool get isSpeakerOn =>
      _speakerOverride ?? lk.AudioManager.instance.isSpeakerOutputPreferred;

  Future<void> toggleSpeaker() async {
    final on = !isSpeakerOn;
    _speakerOverride = on;
    notifyListeners();
    // force: на части телефонов без него звук остаётся в динамике у уха.
    await lk.AudioManager.instance.setSpeakerOutputPreferred(on, force: on);
    // Второй путь, напрямую через Android.
    var applied = await AndroidSystem.setSpeaker(on, callId: callKitId);
    if (applied == false) {
      DeviceReport.logError('speaker', 'Не удалось переключить динамик на $on');
    }
    // Библиотека звонка может перехватить управление звуком уже после нас,
    // поэтому через полсекунды проверяем, куда звук ушёл на самом деле,
    // и при расхождении пробуем ещё раз.
    await Future.delayed(const Duration(milliseconds: 500));
    var state = await AndroidSystem.audioState(callId: callKitId);
    if (_speakerMismatch(state, on)) {
      applied = await AndroidSystem.setSpeaker(on, callId: callKitId);
      await Future.delayed(const Duration(milliseconds: 500));
      state = await AndroidSystem.audioState(callId: callKitId);
    }
    DeviceReport.logAudio({
      ...state,
      'wanted': on ? 'громкий динамик' : 'динамик у уха',
      'applied': applied,
      'livekitPrefersSpeaker':
          lk.AudioManager.instance.isSpeakerOutputPreferred,
    });
    if (PlatformInfos.isAndroid) {
      _route = on ? CallAudioRoute.speaker : CallAudioRoute.phone;
    }
    _updateProximity();
    notifyListeners();
  }

  /// АлХиТех: в видеозвонке звук сразу идёт на громкий динамик. Системная
  /// служба вызовов по умолчанию выводит его к уху, поэтому просим её отдельно.
  /// Если подключены наушники или гарнитура — не трогаем.
  Future<void> _applyVideoSpeaker() async {
    if (!isSpeakerOn) return;
    // Даём системе отметить вызов как активный.
    await Future.delayed(const Duration(milliseconds: 500));
    if (_closed || !isSpeakerOn) return;
    final state = await AndroidSystem.audioState(callId: callKitId);
    final available = state['available'];
    final headset =
        state['wiredHeadset'] == true ||
        (available is List &&
            available.any(
              (d) => d != 'громкий динамик' && d != 'динамик у уха',
            ));
    if (headset) return;
    await AndroidSystem.setSpeaker(true, callId: callKitId);
  }

  /// Звук ушёл не туда, куда просили.
  bool _speakerMismatch(Map<String, Object?> state, bool wantSpeaker) {
    final device = state['device'];
    if (device is! String) return false;
    final isSpeaker = device == 'громкий динамик';
    return isSpeaker != wantSpeaker;
  }

  /// АлХиТех: экран гаснет у уха — только в голосовом разговоре без громкой
  /// связи и без включённой камеры (как в Telegram и WhatsApp).
  void _updateProximity() {
    final liveKitRoom = value.room;
    final connected =
        liveKitRoom != null &&
        liveKitRoom.connectionState == lk.ConnectionState.connected;
    final camera = liveKitRoom?.localParticipant?.isCameraEnabled() == true;
    // Говорят через машину — телефон не у уха, экран гасить незачем.
    final on =
        !_closed &&
        connected &&
        !isSpeakerOn &&
        _route != CallAudioRoute.bluetooth &&
        !camera;
    // Вызывается на каждое изменение в звонке — к системе обращаемся,
    // только когда значение действительно поменялось.
    if (on == _proximityOn) return;
    _proximityOn = on;
    AndroidSystem.setProximity(on).then((held) {
      // 1 — датчик включился, 0 — телефон отказал. Видно в отчёте.
      if (on) DeviceReport.logMetric('proximityHeld', held ? 1 : 0);
    });
    // Пока экраном управляет датчик, нельзя держать экран принудительно
    // включённым: иначе он не погаснет у уха. При видео и громкой связи
    // держим включённым, как раньше — телефон в это время перед глазами.
    _keepScreenOn(!on);
  }

  Future<void> _keepScreenOn(bool enable) async {
    try {
      if (enable) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (e) {
      Logs().w('Wakelock unavailable', e);
    }
  }

  bool _proximityOn = false;

  /// Звонок закрыт (в том числе пока ещё шло соединение).
  bool _closed = false;

  Future<void> selectSpeaker(BuildContext context) async {
    final devices = await lk.Hardware.instance.audioOutputs();
    if (!context.mounted) return;
    if (devices.isEmpty && PlatformInfos.isMobile) {
      final preferSpeaker = lk.AudioManager.instance.isSpeakerOutputPreferred;
      final toggle = await showMenu<bool>(
        context: context,
        position: context.position,
        items: [
          PopupMenuItem(
            value: true,
            child: Row(
              mainAxisSize: .min,
              spacing: 12,
              children: [
                Icon(
                  preferSpeaker
                      ? Icons.check_circle_outlined
                      : Icons.circle_outlined,
                ),
                Expanded(
                  child: Text(
                    L10n.of(context).preferSpeaker,
                    maxLines: 1,
                    overflow: .ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ],
      );
      if (toggle == null) return;
      await lk.AudioManager.instance.setSpeakerOutputPreferred(!preferSpeaker);
      return;
    }
    final source = await _selectMediaDevice(
      context,
      devices,
      value.room?.selectedAudioOutputDeviceId,
    );
    if (source == null) return;
    await value.room?.setAudioOutputDevice(source);
  }
}

/// АлХиТех: в браузере блокировка экрана может быть запрещена
/// или не поддерживаться (Firefox). Это не должно ломать звонок и запись.
Future<void> _safeWakelock(bool enable) async {
  // АлХиТех: во время звонка окно видно поверх экрана блокировки,
  // как в WhatsApp; после звонка — снова только после разблокировки.
  await AndroidSystem.setShowWhenLocked(enable);
  try {
    if (enable) {
      await WakelockPlus.enable();
    } else {
      await WakelockPlus.disable();
    }
  } catch (e) {
    Logs().w('Wakelock unavailable', e);
  }
}
