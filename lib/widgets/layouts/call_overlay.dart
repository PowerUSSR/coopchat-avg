// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:fluffychat/config/app_config.dart';
import 'package:fluffychat/config/themes.dart';
import 'package:fluffychat/pages/call/call_page.dart';
import 'package:fluffychat/utils/android_system.dart';
import 'package:fluffychat/widgets/matrix.dart';
import 'package:material_ui/material_ui.dart';

class CallOverlay extends StatelessWidget {
  final Widget child;
  const CallOverlay({required this.child, super.key});

  @override
  Widget build(BuildContext context) {
    AndroidSystem.listenLockState();
    // АлХиТех: пока окно поверх экрана блокировки, переписки скрыты (Offstage:
    // не рисуются и не нажимаются). Виден только звонок на весь экран, а без
    // звонка — заглушка «Разблокируйте телефон». Как в Signal и Telegram.
    return ValueListenableBuilder<bool?>(
      valueListenable: AndroidSystem.overLock,
      builder: (context, lockState, _) => ValueListenableBuilder(
        valueListenable: Matrix.of(context).activeCallRoomId,
        builder: (context, roomId, _) => ValueListenableBuilder(
          valueListenable: Matrix.of(context).callPosition,
          builder: (context, callPosition, _) {
            // locked — точно заблокировано; hidden — заблокировано ИЛИ ещё
            // неизвестно (тогда переписки тоже скрыты).
            final locked = lockState == true;
            final hidden = lockState != false;
            if (locked && roomId != null && callPosition != .fullScreen) {
              // Заблокировано — звонок только на весь экран.
              WidgetsBinding.instance.addPostFrameCallback((_) {
                Matrix.of(context).callPosition.value = .fullScreen;
              });
            }
            final callFullScreen = locked || callPosition == .fullScreen;
            return Stack(
              children: [
                // Скрыто: не рисуется, не нажимается и не принимает ввод
                // с клавиатуры (в том числе с подключённой по Bluetooth).
                ExcludeFocus(
                  excluding: hidden,
                  child: Offstage(offstage: hidden, child: child),
                ),
                if (roomId != null)
                  AnimatedPositioned(
                    duration: FluffyThemes.animationDuration,
                    curve: FluffyThemes.animationCurve,
                    top: callFullScreen
                        ? 0
                        : callPosition == .top
                        ? 86
                        : null,
                    left: callFullScreen ? 0 : null,
                    right: callFullScreen ? 0 : 8,
                    bottom: callFullScreen ? 0 : null,
                    height: callFullScreen ? null : 256,
                    width: callFullScreen ? null : 256,
                    child: Material(
                      elevation: callFullScreen ? 0 : 4,
                      clipBehavior: .hardEdge,
                      shape: callFullScreen
                          ? null
                          : RoundedRectangleBorder(
                              side: BorderSide(color: Colors.grey),
                              borderRadius: BorderRadius.circular(
                                AppConfig.borderRadius,
                              ),
                            ),
                      child: Navigator(
                        onDidRemovePage: (_) {
                          Matrix.of(context).activeCallRoomId.value = null;
                        },
                        pages: [MaterialPage(child: CallPage(roomId: roomId))],
                      ),
                    ),
                  )
                else if (locked)
                  const Positioned.fill(child: _LockCover())
                else if (hidden)
                  const Positioned.fill(
                    child: ColoredBox(color: Color(0xFF10301C)),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Заглушка поверх блокировки, когда звонка нет (не начался или закончился).
class _LockCover extends StatelessWidget {
  const _LockCover();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF10301C),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.lock_outline, color: Colors.white, size: 64),
              const SizedBox(height: 24),
              const Text(
                'Телефон заблокирован',
                style: TextStyle(color: Colors.white, fontSize: 22),
              ),
              const SizedBox(height: 8),
              const Text(
                'Чтобы открыть переписку, разблокируйте телефон.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70, fontSize: 15),
              ),
              const SizedBox(height: 32),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF1F7A38),
                ),
                onPressed: AndroidSystem.leaveLockScreen,
                child: const Text('Разблокировать'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
