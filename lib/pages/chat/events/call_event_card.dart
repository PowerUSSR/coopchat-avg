// АлХиТех: карточка звонка в переписке, как в WhatsApp: аудио или видео,
// сколько говорили, пропущен ли. Нажатие — перезвонить тем же способом.

import 'package:fluffychat/config/app_config.dart';
import 'package:fluffychat/config/themes.dart';
import 'package:fluffychat/utils/date_time_extension.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/call_history.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call.dart';
import 'package:fluffychat/widgets/avatar.dart';
import 'package:fluffychat/widgets/matrix.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

class CallEventCard extends StatelessWidget {
  final Event event;
  final Timeline timeline;

  const CallEventCard(this.event, {required this.timeline, super.key});

  void _call(BuildContext context, CallSummary summary) {
    final activeCallRoomId = Matrix.of(context).activeCallRoomId;
    // Уже в звонке — второй не начинаем.
    if (activeCallRoomId.value != null) return;
    if (!event.room.hasPermissionForMatrixRtcCall) return;
    requestedMatrixRtcCallIntent = summary.isVideo
        ? MatrixRtcCallIntent.video
        : MatrixRtcCallIntent.voice;
    activeCallRoomId.value = event.room.id;
  }

  IconData _icon(CallSummary summary) {
    if (summary.isGroup) return Icons.groups_outlined;
    if (summary.isVideo) {
      return summary.isMissed
          ? Icons.missed_video_call_outlined
          : Icons.videocam_outlined;
    }
    if (summary.isMissed) return Icons.phone_missed_outlined;
    return summary.isOwn
        ? Icons.phone_forwarded_outlined
        : Icons.phone_callback_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final summary = CallSummary.fromTimeline(event, timeline.events);
    final own = summary.isOwn;
    final color = own
        ? theme.bubbleColor
        : theme.colorScheme.surfaceContainerHigh;
    final textColor = own ? theme.onBubbleColor : theme.colorScheme.onSurface;
    final softColor = textColor.withAlpha(170);
    final subtitle = summary.isGroup && !own
        ? [
            event.senderFromMemoryOrFallback.calcDisplayname(),
            if (summary.subtitle.isNotEmpty) summary.subtitle,
          ].join(' · ')
        : summary.subtitle;
    const hardCorner = Radius.circular(3);
    const roundedCorner = Radius.circular(AppConfig.borderRadius);
    final borderRadius = BorderRadius.only(
      topLeft: own ? roundedCorner : hardCorner,
      topRight: roundedCorner,
      bottomLeft: roundedCorner,
      bottomRight: own ? hardCorner : roundedCorner,
    );

    return Center(
      child: Container(
        constraints: const BoxConstraints(
          maxWidth: FluffyThemes.maxTimelineWidth,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisAlignment: own ? .end : .start,
          children: [
            // Тот же отступ, что у обычных сообщений рядом с аватаркой.
            const SizedBox(width: Avatar.defaultSize + 8),
            Flexible(
              child: Material(
                color: color,
                borderRadius: borderRadius,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _call(context, summary),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 10, 14, 8),
                    child: Row(
                      mainAxisSize: .min,
                      children: [
                        CircleAvatar(
                          radius: 21,
                          backgroundColor: theme.colorScheme.surface.withAlpha(
                            180,
                          ),
                          foregroundColor: summary.isMissed
                              ? theme.colorScheme.error
                              : softColor,
                          child: Icon(_icon(summary), size: 22),
                        ),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Column(
                            crossAxisAlignment: .start,
                            mainAxisSize: .min,
                            children: [
                              Text(
                                summary.title,
                                style: TextStyle(
                                  color: textColor,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 15,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Wrap(
                                spacing: 12,
                                crossAxisAlignment: WrapCrossAlignment.end,
                                children: [
                                  if (subtitle.isNotEmpty)
                                    Text(
                                      subtitle,
                                      style: TextStyle(
                                        color: softColor,
                                        fontSize: 13.5,
                                      ),
                                    ),
                                  Text(
                                    event.originServerTs.localizedTimeOfDay(
                                      context,
                                    ),
                                    style: TextStyle(
                                      color: softColor,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
