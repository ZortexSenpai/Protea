import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:matrix/matrix.dart';

import '../l10n.dart';
import '../mentions.dart';
import '../motion.dart';
import '../nicknames.dart';
import 'mxc_avatar.dart';

/// One entry of the mention suggestions.
sealed class MentionSuggestion {
  const MentionSuggestion();
}

class UserMentionSuggestion extends MentionSuggestion {
  const UserMentionSuggestion(this.user);

  final User user;
}

/// `@room`, offered to users allowed to notify the whole room.
class EveryoneMentionSuggestion extends MentionSuggestion {
  const EveryoneMentionSuggestion();
}

class RoomMentionSuggestion extends MentionSuggestion {
  const RoomMentionSuggestion(this.room);

  final Room room;
}

/// Mention autocomplete for a composer, like Cinny's: a word starting with
/// `@` suggests room members (and `@room`), one starting with `#` suggests
/// joined rooms. Picking a suggestion puts a mention into [controller].
///
/// The composer forwards its key events to [handleKey] first: arrows move
/// through the suggestions, Tab or Enter picks one, Escape closes them
/// until the query changes.
class MentionAutocomplete extends ChangeNotifier {
  MentionAutocomplete({required this.room, required this.controller}) {
    controller.addListener(_update);
  }

  /// The composer's room; a getter, since a page may outlive its room
  /// object.
  final Room Function() room;
  final MentionTextEditingController controller;

  static const maxSuggestions = 10;

  MentionQuery? _query;
  MentionQuery? _dismissed;
  List<MentionSuggestion> _suggestions = const [];
  int _selected = 0;

  /// The full member list, fetched once on the first `@` when the room
  /// only knows some of its members (lazy loading).
  List<User>? _members;
  bool _loadingMembers = false;
  bool _disposed = false;

  List<MentionSuggestion> get suggestions => _suggestions;

  /// Index of the suggestion Tab or Enter would pick.
  int get selected => _selected;

  bool get isOpen => _suggestions.isNotEmpty;

  void _update() {
    final query = mentionQueryOf(controller.value, controller.mentions);
    if (query == _query) return;
    _query = query;
    if (query?.trigger == '@') _loadMembers();
    _show(
      query == null || query == _dismissed
          ? const []
          : search(room(), query, members: _members),
    );
  }

  void _show(List<MentionSuggestion> suggestions) {
    if (suggestions.isEmpty && _suggestions.isEmpty) return;
    _suggestions = suggestions;
    _selected = 0;
    notifyListeners();
  }

  void _loadMembers() {
    final room = this.room();
    if (_members != null || _loadingMembers || room.participantListComplete) {
      return;
    }
    _loadingMembers = true;
    unawaited(
      room
          .requestParticipants(const [
            Membership.join,
            Membership.invite,
            Membership.knock,
          ], true)
          .then(
            (members) {
              if (_disposed) return;
              _members = members;
              final query = _query;
              if (query == null ||
                  query == _dismissed ||
                  query.trigger != '@') {
                return;
              }
              _show(search(room, query, members: members));
            },
            onError: (Object e, StackTrace s) => Logs().w(
              'Could not load the members for mention suggestions',
              e,
              s,
            ),
          )
          .whenComplete(() => _loadingMembers = false),
    );
  }

  /// The suggestions for [query] in [room]: matches at the start of a name
  /// or ID first, then matches anywhere in it. Users come from [members]
  /// when given, else from the members the room knows.
  static List<MentionSuggestion> search(
    Room room,
    MentionQuery query, {
    List<User>? members,
  }) {
    final needle = query.text.toLowerCase();
    final client = room.client;
    if (query.trigger == '#') {
      final rooms = <(int, String, Room)>[];
      for (final candidate in client.rooms) {
        if (candidate.membership != Membership.join ||
            candidate.isSpace ||
            candidate.isDirectChat) {
          continue;
        }
        final name = candidate.nickOrDisplayname;
        final alias = candidate.canonicalAlias;
        final rank = _rank(needle, [
          name,
          if (alias.isNotEmpty) alias.substring(1),
        ]);
        if (rank != null) rooms.add((rank, name.toLowerCase(), candidate));
      }
      rooms.sort(_byRankAndName);
      return [
        for (final (_, _, candidate) in rooms.take(maxSuggestions))
          RoomMentionSuggestion(candidate),
      ];
    }

    final ownId = client.userID;
    final users = <(int, String, User)>[];
    for (final user in members ?? room.getParticipants()) {
      if (user.id == ownId) continue;
      final rank = _rank(needle, [
        nicknameOf(client, user.id),
        user.displayName,
        user.id.substring(1),
      ]);
      if (rank != null) {
        users.add((rank, user.nickOrDisplayname.toLowerCase(), user));
      }
    }
    users.sort(_byRankAndName);
    final everyone =
        ownId != null &&
        'room'.startsWith(needle) &&
        room.canSendNotification(ownId);
    return [
      if (everyone && needle.isNotEmpty) const EveryoneMentionSuggestion(),
      for (final (_, _, user) in users.take(maxSuggestions))
        UserMentionSuggestion(user),
      if (everyone && needle.isEmpty) const EveryoneMentionSuggestion(),
    ];
  }

  static int _byRankAndName<T>((int, String, T) a, (int, String, T) b) {
    final byRank = a.$1.compareTo(b.$1);
    return byRank != 0 ? byRank : a.$2.compareTo(b.$2);
  }

  /// 0 when a key starts with [needle], 1 when one contains it, else null.
  static int? _rank(String needle, Iterable<String?> keys) {
    if (needle.isEmpty) return 0;
    int? rank;
    for (final key in keys) {
      if (key == null) continue;
      final lower = key.toLowerCase();
      if (lower.startsWith(needle)) return 0;
      if (lower.contains(needle)) rank = 1;
    }
    return rank;
  }

  /// Replaces the query with the suggestion at [index] (default: the
  /// selected one).
  void accept([int? index]) {
    final query = _query;
    if (query == null || _suggestions.isEmpty) return;
    switch (_suggestions[index ?? _selected]) {
      case UserMentionSuggestion(:final user):
        controller.insertMention(
          query.range,
          kind: MentionKind.user,
          id: user.id,
          label: userMentionLabel(user),
        );
      case EveryoneMentionSuggestion():
        controller.insertMention(
          query.range,
          kind: MentionKind.everyone,
          id: everyoneMentionId,
          label: everyoneMentionId,
        );
      case RoomMentionSuggestion(:final room):
        final id = roomMentionId(room);
        controller.insertMention(
          query.range,
          kind: MentionKind.room,
          id: id,
          label: id,
        );
    }
  }

  /// Closes the suggestions until the query changes. Also used after
  /// filling the composer programmatically (a draft, a message to edit),
  /// which shouldn't open them on its own.
  void dismiss() {
    _dismissed = _query;
    if (_suggestions.isEmpty) return;
    _suggestions = const [];
    notifyListeners();
  }

  KeyEventResult handleKey(KeyEvent event) {
    if (_suggestions.isEmpty || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowUp) {
      final step = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      _selected = (_selected + step) % _suggestions.length;
      notifyListeners();
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isShiftPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.tab ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      accept();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      dismiss();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _disposed = true;
    controller.removeListener(_update);
    super.dispose();
  }
}

/// The suggestions of [autocomplete], rising out of the composer below.
class MentionSuggestionPanel extends StatelessWidget {
  const MentionSuggestionPanel({
    super.key,
    required this.autocomplete,
    this.margin = const EdgeInsets.fromLTRB(8, 4, 8, 0),
  });

  final MentionAutocomplete autocomplete;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: autocomplete,
      builder: (context, _) => CollapsiblePanel(
        axis: Axis.vertical,
        alignment: Alignment.bottomCenter,
        // A snapshot, so the panel keeps showing them while it collapses.
        child: autocomplete.isOpen
            ? _SuggestionList(
                client: autocomplete.room().client,
                suggestions: autocomplete.suggestions,
                selected: autocomplete.selected,
                onSelect: autocomplete.accept,
                margin: margin,
              )
            : null,
      ),
    );
  }
}

class _SuggestionList extends StatefulWidget {
  const _SuggestionList({
    required this.client,
    required this.suggestions,
    required this.selected,
    required this.onSelect,
    required this.margin,
  });

  final Client client;
  final List<MentionSuggestion> suggestions;
  final int selected;
  final ValueChanged<int> onSelect;
  final EdgeInsetsGeometry margin;

  @override
  State<_SuggestionList> createState() => _SuggestionListState();
}

class _SuggestionListState extends State<_SuggestionList> {
  static const _rowHeight = 48.0;
  final _scrollController = ScrollController();

  @override
  void didUpdateWidget(_SuggestionList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected != widget.selected) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
    }
  }

  void _revealSelected() {
    if (!mounted || !_scrollController.hasClients) return;
    final position = _scrollController.position;
    final top = widget.selected * _rowHeight;
    final bottom = top + _rowHeight;
    if (top < position.pixels) {
      _scrollController.jumpTo(top);
    } else if (bottom > position.pixels + position.viewportDimension) {
      _scrollController.jumpTo(bottom - position.viewportDimension);
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      margin: widget.margin,
      constraints: const BoxConstraints(maxHeight: 240),
      // Material so the tiles' ink renders on the panel color.
      child: Material(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: ListView.builder(
          controller: _scrollController,
          shrinkWrap: true,
          itemExtent: _rowHeight,
          itemCount: widget.suggestions.length,
          itemBuilder: (context, index) => _tile(context, index),
        ),
      ),
    );
  }

  Widget _tile(BuildContext context, int index) {
    final client = widget.client;
    final (leading, title, subtitle) = switch (widget.suggestions[index]) {
      UserMentionSuggestion(:final user) => (
        MxcAvatar(
          client: client,
          name: user.nickOrDisplayname,
          avatarUrl: user.avatarUrl,
          radius: 12,
        ),
        user.nickOrDisplayname,
        user.id,
      ),
      EveryoneMentionSuggestion() => (
        const CircleAvatar(radius: 12, child: Icon(Icons.groups, size: 14)),
        everyoneMentionId,
        context.l10n.mentionEveryone,
      ),
      RoomMentionSuggestion(:final room) => (
        MxcAvatar(
          client: client,
          name: room.nickOrDisplayname,
          avatarUrl: room.avatar,
          radius: 12,
        ),
        room.nickOrDisplayname,
        roomMentionId(room),
      ),
    };
    return ListTile(
      dense: true,
      selected: index == widget.selected,
      selectedTileColor: Theme.of(
        context,
      ).colorScheme.primary.withValues(alpha: 0.12),
      leading: leading,
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: () => widget.onSelect(index),
    );
  }
}
