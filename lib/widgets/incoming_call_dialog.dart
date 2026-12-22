// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// АлХиТех: окно входящего звонка в веб-версии и программе для ПК —
// в стиле макета «Входящий звонок» (экраны 1 и 2).

import 'dart:async';

import 'package:fluffychat/utils/call_decline.dart';
import 'package:fluffychat/utils/matrix_live_kit_calls/matrix_live_kit_call.dart';
import 'package:fluffychat/widgets/avatar.dart';
import 'package:fluffychat/widgets/pulsating_widget.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// Что выбрал человек в окне входящего звонка.
enum IncomingCallAnswer { decline, message, voice, video }

class IncomingCallDialog extends StatefulWidget {
  final Event event;
  const IncomingCallDialog({required this.event, super.key});

  @override
  State<IncomingCallDialog> createState() => _IncomingCallDialogState();
}

class _IncomingCallDialogState extends State<IncomingCallDialog> {
  final AudioPlayer _player = AudioPlayer();

  StreamSubscription? _onSync;

  @override
  void initState() {
    _initAudioPlayer();
    // АлХиТех: подгрузить фото собеседника, если его ещё нет в памяти.
    final room = widget.event.room;
    final partner = room.directChatMatrixID;
    if (partner != null && room.avatar == null) {
      room.requestUser(partner, ignoreErrors: true).then((_) {
        if (mounted) setState(() {});
      });
    }
    _onSync = widget.event.room.client.onSync.stream.listen((_) {
      if (!mounted) return;
      // Смотрим на самого звонящего: чужая забытая отметка «я в звонке»
      // не должна держать окно открытым.
      if (!widget.event.room.getActiveMatrixRtcMembers().any(
        (member) => member.senderId == widget.event.senderId,
      )) {
        Logs().i('The other party has ended the call');
        Navigator.of(context).pop();
      } else if (widget.event.room.getActiveMatrixRtcMembers().any(
        (member) =>
            member.senderId == widget.event.room.client.userID! &&
            member.deviceId != widget.event.room.client.deviceID!,
      )) {
        Logs().i('User has accepted the call on a different device');
        Navigator.of(context).pop();
      } else if (CallDecline.hasDeclined(
        widget.event.room,
        widget.event.eventId,
        widget.event.room.client.userID,
      )) {
        Logs().i('User has declined the call on a different device');
        Navigator.of(context).pop();
      }
    });
    final timeout =
        widget.event.tryParseRtcNotificationContent()?.lifetime ??
        RtcNotificationContent.defaultLifetime;
    Future.delayed(timeout).then((_) {
      if (!mounted) return;
      Navigator.of(context).pop();
    });
    super.initState();
  }

  Future<void> _initAudioPlayer() async {
    try {
      await _player.setAsset('assets/sounds/call_ring.mp3');
      await _player.setLoopMode(.one);
      await _player.play();
    } catch (e) {
      Logs().w('Unable to play ringtone', e);
    }
  }

  @override
  void dispose() {
    _onSync?.cancel();
    _player.stop();
    _player.dispose();
    super.dispose();
  }

  void _answer(IncomingCallAnswer answer) => Navigator.of(context).pop(answer);

  @override
  Widget build(BuildContext context) {
    final displayname = widget.event.room.getLocalizedDisplayname();
    final avatar = widget.event.room.avatar;
    // АлХиТех: аудио или видео — из уведомления, а если там нет, из отметки
    // звонящего «я в звонке».
    final eventIntent = widget.event.content.tryGet<String>('m.call.intent');
    final isVideo = eventIntent != null
        ? eventIntent != MatrixRtcCallIntent.voice.name
        : widget.event.room.activeMatrixRtcCallIntent != MatrixRtcCallIntent.voice;
    const background = Color(0xFF10301C);
    const chip = Color(0xFF1D4A2D);
    const soft = Color(0xFFCFE6D3);

    return Dialog(
      backgroundColor: background,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
          child: Column(
            mainAxisSize: .min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: chip,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisSize: .min,
                  spacing: 8,
                  children: [
                    Icon(
                      isVideo ? Icons.videocam_outlined : Icons.call_outlined,
                      size: 16,
                      color: const Color(0xFF8FE3A0),
                    ),
                    Text(
                      isVideo
                          ? 'АлХиТех Чат · видеозвонок'
                          : 'АлХиТех Чат · аудиозвонок',
                      style: const TextStyle(fontSize: 13, color: soft),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 32),
              PulsatingWidget(
                spreadRadius: 14.0,
                color: const Color(0xFF3F8A57),
                child: Avatar(mxContent: avatar, name: displayname, size: 112),
              ),
              const SizedBox(height: 24),
              Text(
                displayname,
                textAlign: .center,
                style: const TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w500,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                isVideo ? 'Хочет видеозвонок…' : 'Звонит вам…',
                style: const TextStyle(fontSize: 15, color: soft),
              ),
              const SizedBox(height: 40),
              Row(
                mainAxisAlignment: .spaceBetween,
                crossAxisAlignment: .start,
                children: [
                  _RoundAction(
                    label: 'Отклонить',
                    icon: Icons.call_end,
                    color: const Color(0xFFD93A32),
                    onPressed: () => _answer(IncomingCallAnswer.decline),
                  ),
                  if (isVideo)
                    _RoundAction(
                      label: 'Без видео',
                      icon: Icons.call,
                      color: const Color(0xFF3E5247),
                      onPressed: () => _answer(IncomingCallAnswer.voice),
                    )
                  else
                    _RoundAction(
                      label: 'Сообщение',
                      icon: Icons.chat_bubble_outline,
                      color: chip,
                      small: true,
                      onPressed: () => _answer(IncomingCallAnswer.message),
                    ),
                  _RoundAction(
                    label: isVideo ? 'С видео' : 'Принять',
                    icon: isVideo ? Icons.videocam : Icons.call,
                    color: const Color(0xFF2FA352),
                    onPressed: () => _answer(
                      isVideo
                          ? IncomingCallAnswer.video
                          : IncomingCallAnswer.voice,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoundAction extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;
  final bool small;
  final VoidCallback onPressed;

  const _RoundAction({
    required this.label,
    required this.icon,
    required this.color,
    required this.onPressed,
    this.small = false,
  });

  @override
  Widget build(BuildContext context) {
    final size = small ? 56.0 : 72.0;
    return SizedBox(
      width: 96,
      child: Column(
        mainAxisSize: .min,
        spacing: 10,
        children: [
          SizedBox(
            height: 72,
            child: Center(
              child: Material(
                color: color,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onPressed,
                  child: SizedBox(
                    width: size,
                    height: size,
                    child: Icon(
                      icon,
                      color: Colors.white,
                      size: small ? 24 : 30,
                      semanticLabel: label,
                    ),
                  ),
                ),
              ),
            ),
          ),
          Text(
            label,
            textAlign: .center,
            style: const TextStyle(fontSize: 14, color: Color(0xFFE4F2E6)),
          ),
        ],
      ),
    );
  }
}
