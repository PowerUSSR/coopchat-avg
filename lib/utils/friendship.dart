// АлХиТех: «Друзья».
//
// Друг — это человек, с которым есть принятый личный чат.
// Заявка в друзья — приглашение в личный чат.
// Удаление из друзей не удаляет переписку: в личном чате ставится отметка
// ru.alchetech.friendship = removed, и писать/звонить нельзя, пока один
// не отправит заявку снова (pending), а другой её не примет (active).

import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:fluffychat/widgets/avatar.dart';
import 'package:fluffychat/widgets/future_loading_dialog.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

const String friendshipEventType = 'ru.alchetech.friendship';

extension FriendshipRoom on Room {
  Map<String, Object?>? get _friendship =>
      getState(friendshipEventType)?.content;

  /// active (по умолчанию) | pending | removed
  String get friendshipStatus {
    final status = _friendship?['status'];
    return status is String ? status : 'active';
  }

  /// Кто последним менял отметку (кто отправил заявку или удалил).
  String? get friendshipBy {
    final by = _friendship?['by'];
    return by is String ? by : null;
  }

  /// Можно ли писать и звонить. Для групп — всегда да.
  bool get isFriendActive =>
      !isDirectChat || membership != Membership.join
          ? true
          : friendshipStatus == 'active';

  /// Входящая повторная заявка (после удаления из друзей).
  bool get hasIncomingFriendRequest =>
      isDirectChat &&
      membership == Membership.join &&
      friendshipStatus == 'pending' &&
      friendshipBy != client.userID;

  /// Новый человек приглашает в личный чат — тоже заявка в друзья.
  bool get isFriendInvite => isDirectChat && membership == Membership.invite;

  /// Показывать во вкладке «Друзья».
  bool get isFriendForList =>
      !isSpace &&
      isDirectChat &&
      membership == Membership.join &&
      friendshipStatus != 'removed' &&
      !hasIncomingFriendRequest;

  Future<void> setFriendship(String status) => client.setRoomStateWithKey(
    id,
    friendshipEventType,
    '',
    {'status': status, 'by': client.userID},
  );

  String friendName(BuildContext context) =>
      getLocalizedDisplayname(MatrixLocals(L10n.of(context)));
}

/// Карточка заявки в друзья (новое приглашение или повторная заявка).
class FriendRequestCard extends StatelessWidget {
  final Room room;
  const FriendRequestCard({required this.room, super.key});

  Future<void> _accept(BuildContext context) async {
    await showFutureLoadingDialog(
      context: context,
      future: () async {
        if (room.membership == Membership.invite) {
          await room.join();
        } else {
          await room.setFriendship('active');
        }
      },
    );
  }

  Future<void> _decline(BuildContext context) async {
    await showFutureLoadingDialog(
      context: context,
      future: () async {
        if (room.membership == Membership.invite) {
          await room.leave();
        } else {
          await room.setFriendship('removed');
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = room.friendName(context);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Avatar(mxContent: room.avatar, name: name, size: 48),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      Text(
                        room.isFriendInvite
                            ? 'хочет добавить вас в друзья'
                            : 'снова хочет добавить вас в друзья',
                        style: TextStyle(
                          fontSize: 13,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton(
                    onPressed: () => _accept(context),
                    child: const Text('Принять'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => _decline(context),
                    child: const Text('Отклонить'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Верх вкладки «Друзья»: кнопка «Добавить друга» и заявки.
class FriendsHeader extends StatelessWidget {
  final Client client;
  const FriendsHeader({required this.client, super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final requests = client.rooms
        .where((r) => r.isFriendInvite || r.hasIncomingFriendRequest)
        .toList();
    final labelStyle = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w500,
      letterSpacing: 0.3,
      color: theme.colorScheme.primary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: OutlinedButton.icon(
            onPressed: () => context.go('/rooms/newprivatechat'),
            icon: const Icon(Icons.person_add_alt_1_outlined),
            label: const Text('Добавить друга'),
          ),
        ),
        if (requests.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text('ЗАЯВКИ В ДРУЗЬЯ · ${requests.length}', style: labelStyle),
          ),
          for (final room in requests)
            FriendRequestCard(room: room, key: ValueKey('fr_${room.id}')),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text('ДРУЗЬЯ', style: labelStyle),
        ),
      ],
    );
  }
}

/// Вместо поля ввода в личном чате, когда вы не друзья.
class FriendshipBanner extends StatelessWidget {
  final Room room;
  const FriendshipBanner({required this.room, super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = room.friendshipStatus;
    final byMe = room.friendshipBy == room.client.userID;
    final name = room.friendName(context);

    if (room.hasIncomingFriendRequest) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: FriendRequestCard(room: room),
      );
    }

    final String text;
    Widget? action;
    if (status == 'pending' && byMe) {
      text =
          'Заявка в друзья отправлена. Писать и звонить можно будет, '
          'когда $name её примет.';
    } else {
      text = byMe
          ? 'Вы удалили $name из друзей. Переписка сохранена.'
          : '$name удалил(а) вас из друзей. Переписка сохранена.';
      action = FilledButton.icon(
        icon: const Icon(Icons.person_add_alt_1_outlined),
        label: const Text('Добавить в друзья снова'),
        onPressed: () => showFutureLoadingDialog(
          context: context,
          future: () => room.setFriendship('pending'),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            text,
            textAlign: TextAlign.center,
            style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
          ),
          if (action != null) ...[const SizedBox(height: 8), action],
        ],
      ),
    );
  }
}
