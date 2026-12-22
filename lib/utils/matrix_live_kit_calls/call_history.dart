// АлХиТех: чем закончился звонок — для карточки в переписке, как в WhatsApp.
//
// Отдельных сообщений о звонках чат не шлёт: всё нужное уже есть в ленте.
// Вызов — событие «звонок», а отметки «я в звонке» / «вышел» каждый участник
// ставит сам. По ним и считаем: ответили ли и сколько говорили. Поэтому
// карточки появляются и у звонков, сделанных до этого обновления.

import 'package:fluffychat/utils/call_decline.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call_member.dart';
import 'package:matrix/matrix.dart';

enum CallOutcome {
  /// Телефон собеседника ещё звонит.
  ringing,

  /// Разговор идёт сейчас.
  ongoing,

  /// Поговорили.
  answered,

  /// Нажали «Отклонить».
  declined,

  /// Не ответили или звонящий положил трубку раньше.
  unanswered,
}

extension CallEventExtension on Event {
  /// Событие «звонок» (в том числе групповой).
  bool get isCallEvent => type == RtcNotificationContent.eventType;
}

class CallSummary {
  final CallOutcome outcome;
  final bool isVideo;
  final bool isOwn;
  final bool isGroup;

  /// Сколько говорили. null — неизвестно (например, чат закрылся сам).
  final Duration? duration;

  const CallSummary({
    required this.outcome,
    required this.isVideo,
    required this.isOwn,
    required this.isGroup,
    this.duration,
  });

  /// Входящий, на который не ответили.
  bool get isMissed => !isOwn && !isGroup && outcome == .unanswered;

  String get title {
    if (isGroup) return isVideo ? 'Групповой видеозвонок' : 'Групповой звонок';
    if (isMissed) {
      return isVideo ? 'Пропущенный видеозвонок' : 'Пропущенный аудиозвонок';
    }
    return isVideo ? 'Видеозвонок' : 'Аудиозвонок';
  }

  /// Вторая строка карточки. Пустая, если сказать нечего.
  String get subtitle => switch (outcome) {
    CallOutcome.ringing => isOwn ? 'Вызов…' : 'Входящий вызов…',
    CallOutcome.ongoing => 'Идёт разговор',
    CallOutcome.declined => 'Отклонён',
    CallOutcome.unanswered =>
      isMissed ? 'Нажмите, чтобы перезвонить' : 'Нет ответа',
    CallOutcome.answered => switch (duration) {
      final duration? => _formatDuration(duration),
      null => '',
    },
  };

  static String _formatDuration(Duration duration) {
    if (duration.inSeconds < 60) return '${duration.inSeconds} с';
    if (duration.inMinutes < 60) return '${duration.inMinutes} мин';
    final minutes = duration.inMinutes % 60;
    return minutes == 0
        ? '${duration.inHours} ч'
        : '${duration.inHours} ч $minutes мин';
  }

  static bool _isMember(Event event) =>
      event.type == MatrixRtcCallMember.eventType;

  static bool _isGroup(Event call) =>
      call.content.tryGet<String>('notification_type') != 'ring';

  static bool _isOwn(Event call) => call.senderId == call.room.client.userID;

  static bool _isStillRinging(Event call) {
    final lifetime = Duration(
      milliseconds:
          call.content.tryGet<int>('lifetime') ??
          RtcNotificationContent.defaultLifetime.inMilliseconds,
    );
    // Запас — на дорогу до сервера и небольшой сбой часов.
    return DateTime.now().difference(call.originServerTs) <
        lifetime + const Duration(seconds: 15);
  }

  /// По ленте чата. [events] — от новых к старым, как в [Timeline].
  factory CallSummary.fromTimeline(Event call, List<Event> events) {
    final index = events.indexWhere((e) => e.eventId == call.eventId);
    final isGroup = _isGroup(call);

    // Аудио или видео: новые версии пишут это в самом звонке, у старых —
    // берём из отметки звонящего, поставленной перед вызовом.
    var intent = call.content.tryGet<String>('m.call.intent');
    if (intent == null && index != -1) {
      for (var i = index + 1; i < events.length && i <= index + 10; i++) {
        final e = events[i];
        if (e.isCallEvent) break;
        if (_isMember(e) &&
            e.senderId == call.senderId &&
            e.content.isNotEmpty) {
          intent = e.content.tryGet<String>('m.call.intent');
          break;
        }
      }
    }

    // Кто сейчас в звонке. Звонящий вошёл ещё до вызова.
    const caller = 'caller';
    final active = <String>{caller};
    DateTime? answeredAt, endedAt;
    var isLatest = true;
    var declined = false;
    for (var i = index - 1; i >= 0; i--) {
      final e = events[i];
      if (e.isCallEvent) {
        isLatest = false; // дальше уже следующий звонок
        break;
      }
      if (!_isMember(e)) continue;
      final isCaller = e.senderId == call.senderId;
      if (CallDecline.isDecline(e)) {
        if (!isCaller) declined = true;
        continue;
      }
      final key = isCaller ? caller : e.stateKey ?? e.senderId;
      if (e.content.isNotEmpty) {
        active.add(key);
        if (!isCaller) answeredAt ??= e.originServerTs;
      } else {
        active.remove(key);
      }
      // Один на один разговор кончается, когда вышел любой из двоих,
      // групповой — когда вышли все.
      final isOver = active.isEmpty || (!isGroup && active.length < 2);
      if (isOver && (answeredAt != null || !active.contains(caller))) {
        endedAt = e.originServerTs;
        break;
      }
    }

    final CallOutcome outcome;
    if (declined && answeredAt == null) {
      outcome = .declined;
    } else if (endedAt != null) {
      outcome = answeredAt == null ? .unanswered : .answered;
    } else if (!isLatest || !call.room.hasActiveMatrixRtcCall) {
      outcome = answeredAt == null ? .unanswered : .answered;
    } else if (answeredAt != null || isGroup) {
      outcome = .ongoing;
    } else {
      outcome = _isStillRinging(call) ? .ringing : .unanswered;
    }

    return CallSummary(
      outcome: outcome,
      isVideo: intent != MatrixRtcCallIntent.voice.name,
      isOwn: _isOwn(call),
      isGroup: isGroup,
      duration: answeredAt == null ? null : endedAt?.difference(answeredAt),
    );
  }

  /// Короткая строка для списка чатов. Ленты там нет, поэтому смотрим только
  /// последние отметки участников.
  static String preview(Event call) {
    final room = call.room;
    final isOwn = _isOwn(call);
    final isGroup = _isGroup(call);
    final members =
        room.states[MatrixRtcCallMember.eventType]?.values
            .whereType<Event>()
            .where((e) => e.originServerTs.isAfter(call.originServerTs)) ??
        const <Event>[];
    final answered = members.any(
      (e) => e.senderId != call.senderId && !CallDecline.isDecline(e),
    );
    final declined = members.any(
      (e) => e.senderId != call.senderId && CallDecline.isDecline(e),
    );
    final active = room.hasActiveMatrixRtcCall;
    final summary = CallSummary(
      outcome: answered
          ? (active ? CallOutcome.ongoing : CallOutcome.answered)
          : declined
          ? CallOutcome.declined
          : active && _isStillRinging(call)
          ? CallOutcome.ringing
          : CallOutcome.unanswered,
      isVideo:
          (call.content.tryGet<String>('m.call.intent') ??
              room.activeMatrixRtcCallIntent?.name) ==
          MatrixRtcCallIntent.video.name,
      isOwn: isOwn,
      isGroup: isGroup,
    );
    if (isGroup || summary.isMissed) return summary.title;
    return '${isOwn ? 'Исходящий' : 'Входящий'} ${summary.title.toLowerCase()}';
  }
}
