// Mentions in the composer, modelled on Cinny: a mention is an entity that
// knows which user or room it points at, not text that gets matched against
// display names when the message is sent. The text field shows each one as
// a pill-styled span; editing next to it shifts it along, deleting into it
// removes all of it.
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// What a composer mention points at.
enum MentionKind {
  /// A user, by Matrix user ID.
  user,

  /// A room, by alias or room ID.
  room,

  /// Everyone in the current room (`@room`).
  everyone,
}

/// The ID stored for [MentionKind.everyone] mentions.
const everyoneMentionId = '@room';

/// A mention in the composer: the characters `[start, end)` of the text,
/// which are also its label, stand for [id].
@immutable
class ComposerMention {
  const ComposerMention({
    required this.kind,
    required this.id,
    required this.start,
    required this.end,
  });

  final MentionKind kind;

  /// User ID, room alias or room ID; [everyoneMentionId] for `@room`.
  final String id;
  final int start;
  final int end;

  ComposerMention shift(int delta) => ComposerMention(
    kind: kind,
    id: id,
    start: start + delta,
    end: end + delta,
  );

  Map<String, Object> toJson() => {
    'kind': kind.name,
    'id': id,
    'start': start,
    'end': end,
  };

  static ComposerMention? fromJson(Object? json) {
    if (json is! Map) return null;
    final kind = MentionKind.values.asNameMap()[json['kind']];
    final id = json['id'];
    final start = json['start'];
    final end = json['end'];
    if (kind == null || id is! String || start is! int || end is! int) {
      return null;
    }
    return ComposerMention(kind: kind, id: id, start: start, end: end);
  }

  @override
  bool operator ==(Object other) =>
      other is ComposerMention &&
      other.kind == kind &&
      other.id == id &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(kind, id, start, end);

  @override
  String toString() => 'ComposerMention($kind, $id, $start-$end)';
}

/// Composer text together with its mentions, whose offsets index [text].
@immutable
class ComposerContent {
  ComposerContent(this.text, [List<ComposerMention> mentions = const []])
    : mentions = validMentions(text, mentions);

  final String text;

  /// Sorted by position, non-overlapping and inside [text].
  final List<ComposerMention> mentions;

  bool get isEmpty => text.trim().isEmpty;

  /// The text from [start] on, with the mentions in it.
  ComposerContent substring(int start) =>
      ComposerContent(text.substring(start), [
        for (final mention in mentions)
          if (mention.start >= start) mention.shift(-start),
      ]);

  /// Without leading and trailing whitespace.
  ComposerContent trim() {
    final trimmedStart = text.length - text.trimLeft().length;
    final trimmed = text.trim();
    return ComposerContent(trimmed, [
      for (final mention in mentions)
        if (mention.start >= trimmedStart &&
            mention.end - trimmedStart <= trimmed.length)
          mention.shift(-trimmedStart),
    ]);
  }

  /// The mentions as JSON, for keeping a draft.
  String mentionsToJson() =>
      jsonEncode([for (final mention in mentions) mention.toJson()]);

  /// Restores a draft saved as [text] and [mentionsToJson]; mentions that
  /// no longer fit the text are dropped.
  static ComposerContent fromDraft(String text, String? mentionsJson) {
    if (mentionsJson == null) return ComposerContent(text);
    Object? decoded;
    try {
      decoded = jsonDecode(mentionsJson);
    } on FormatException {
      return ComposerContent(text);
    }
    return ComposerContent(text, [
      if (decoded is List)
        for (final json in decoded) ?ComposerMention.fromJson(json),
    ]);
  }

  @override
  bool operator ==(Object other) =>
      other is ComposerContent &&
      other.text == text &&
      listEquals(other.mentions, mentions);

  @override
  int get hashCode => Object.hash(text, Object.hashAll(mentions));

  @override
  String toString() => 'ComposerContent("$text", $mentions)';
}

/// [mentions] sorted, without the ones that overlap an earlier one or
/// don't fit [text].
List<ComposerMention> validMentions(
  String text,
  List<ComposerMention> mentions,
) {
  final sorted = [...mentions]..sort((a, b) => a.start.compareTo(b.start));
  final valid = <ComposerMention>[];
  var end = 0;
  for (final mention in sorted) {
    if (mention.start < end ||
        mention.end <= mention.start ||
        mention.end > text.length) {
      continue;
    }
    valid.add(mention);
    end = mention.end;
  }
  return List.unmodifiable(valid);
}

/// Text field controller that keeps track of the mentions in its text.
///
/// Every text change is diffed against the previous text to move the
/// mentions along. A deletion that reaches into a mention removes the whole
/// mention, like deleting a pill in Cinny; typing inside one turns it back
/// into plain text. Undo and redo restore a text's mentions with it.
class MentionTextEditingController extends TextEditingController {
  MentionTextEditingController({super.text});

  List<ComposerMention> _mentions = const [];

  /// Texts recently shown with mentions in them, so undo (which only
  /// restores text) brings the mentions back as well.
  final _history = <String, List<ComposerMention>>{};
  static const _historyLimit = 50;

  List<ComposerMention> get mentions => _mentions;

  ComposerContent get content => ComposerContent(text, _mentions);

  /// Replaces text and mentions at once, with the caret at the end.
  set content(ComposerContent content) {
    _mentions = content.mentions;
    _remember(content.text, _mentions);
    super.value = TextEditingValue(
      text: content.text,
      selection: TextSelection.collapsed(offset: content.text.length),
    );
  }

  /// Replaces [range] with a mention of [id] labelled [label], followed by
  /// a space, and puts the caret after that space.
  void insertMention(
    TextRange range, {
    required MentionKind kind,
    required String id,
    required String label,
  }) {
    final text = this.text;
    final after = text.substring(range.end);
    final hasSpace = after.isNotEmpty && after.trimLeft().length < after.length;
    final inserted = hasSpace ? label : '$label ';
    final delta = inserted.length - (range.end - range.start);
    final newText = text.replaceRange(range.start, range.end, inserted);
    final mentions = validMentions(newText, [
      for (final mention in _mentions)
        if (mention.end <= range.start)
          mention
        else if (mention.start >= range.end)
          mention.shift(delta),
      ComposerMention(
        kind: kind,
        id: id,
        start: range.start,
        end: range.start + label.length,
      ),
    ]);
    _mentions = mentions;
    _remember(newText, mentions);
    super.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(
        offset: range.start + label.length + 1,
      ),
    );
  }

  @override
  set value(TextEditingValue newValue) {
    final old = super.value;
    if (newValue.text == old.text) {
      super.value = newValue;
      return;
    }
    final remembered = _history[newValue.text];
    if (remembered != null) {
      _mentions = remembered;
      super.value = newValue;
      return;
    }
    if (_mentions.isEmpty) {
      super.value = newValue;
      return;
    }
    final (:value, :mentions) = applyTextEdit(old, newValue, _mentions);
    _mentions = mentions;
    _remember(value.text, mentions);
    super.value = value;
  }

  /// Empties the field and forgets its mentions, including those undo
  /// could bring back: after a send, the same text typed again is new.
  @override
  void clear() {
    _history.clear();
    super.clear();
  }

  void _remember(String text, List<ComposerMention> mentions) {
    if (mentions.isEmpty) return;
    _history.remove(text);
    _history[text] = mentions;
    if (_history.length > _historyLimit) _history.remove(_history.keys.first);
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (_mentions.isEmpty) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final text = this.text;
    final composing = withComposing && value.isComposingRangeValid
        ? value.composing
        : TextRange.empty;
    final colorScheme = Theme.of(context).colorScheme;
    final mentionStyle = TextStyle(
      color: colorScheme.primary,
      backgroundColor: colorScheme.primary.withValues(alpha: 0.15),
    );
    final cuts = <int>{
      0,
      text.length,
      for (final mention in _mentions) ...[mention.start, mention.end],
      if (composing.isValid) ...[composing.start, composing.end],
    }.where((cut) => cut >= 0 && cut <= text.length).toList()..sort();
    return TextSpan(
      style: style,
      children: [
        for (var i = 0; i + 1 < cuts.length; i++)
          TextSpan(
            text: text.substring(cuts[i], cuts[i + 1]),
            style: _segmentStyle(cuts[i], cuts[i + 1], composing, mentionStyle),
          ),
      ],
    );
  }

  TextStyle? _segmentStyle(
    int start,
    int end,
    TextRange composing,
    TextStyle mentionStyle,
  ) {
    final inMention = _mentions.any(
      (mention) => mention.start <= start && end <= mention.end,
    );
    final inComposing =
        composing.isValid && composing.start <= start && end <= composing.end;
    if (!inComposing) return inMention ? mentionStyle : null;
    const underline = TextStyle(decoration: TextDecoration.underline);
    return inMention ? mentionStyle.merge(underline) : underline;
  }
}

/// Moves [mentions] of [old] along with the edit that turned it into
/// [newValue]. A deletion reaching into a mention is widened to remove the
/// whole mention (the returned value then differs from [newValue]).
@visibleForTesting
({TextEditingValue value, List<ComposerMention> mentions}) applyTextEdit(
  TextEditingValue old,
  TextEditingValue newValue,
  List<ComposerMention> mentions,
) {
  final oldText = old.text;
  final newText = newValue.text;
  final maxCommon = math.min(oldText.length, newText.length);
  var prefix = 0;
  while (prefix < maxCommon &&
      oldText.codeUnitAt(prefix) == newText.codeUnitAt(prefix)) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < maxCommon - prefix &&
      oldText.codeUnitAt(oldText.length - 1 - suffix) ==
          newText.codeUnitAt(newText.length - 1 - suffix)) {
    suffix++;
  }
  // Where repeated characters make the edit ambiguous ("@" typed in front
  // of "@Bob"), the caret tells: an edit ends where it leaves the caret.
  final selection = newValue.selection;
  if (selection.isValid &&
      selection.isCollapsed &&
      selection.baseOffset <= newText.length) {
    final caret = selection.baseOffset;
    final tail = newText.length - caret;
    if (tail <= oldText.length && oldText.endsWith(newText.substring(caret))) {
      suffix = tail;
      prefix = math.min(prefix, math.min(caret, oldText.length - tail));
    }
  }
  final oldEnd = oldText.length - suffix;
  final newEnd = newText.length - suffix;
  final removed = oldText.substring(prefix, oldEnd);
  final inserted = newText.substring(prefix, newEnd);

  if (inserted.isEmpty && removed.isNotEmpty) {
    var start = prefix;
    var end = oldEnd;
    for (final mention in mentions) {
      if (mention.start < end && mention.end > start) {
        if (mention.start < start) start = mention.start;
        if (mention.end > end) end = mention.end;
      }
    }
    if (start != prefix || end != oldEnd) {
      return (
        value: TextEditingValue(
          text: oldText.replaceRange(start, end, ''),
          selection: TextSelection.collapsed(offset: start),
        ),
        mentions: [
          for (final mention in mentions)
            if (mention.end <= start)
              mention
            else if (mention.start >= end)
              mention.shift(start - end),
        ],
      );
    }
  }

  final delta = newText.length - oldText.length;
  // A replaced span that still holds its old text, like a selection
  // wrapped in markdown markers, takes its mentions along.
  final keptAt = removed.isEmpty ? -1 : inserted.indexOf(removed);
  return (
    value: newValue,
    mentions: [
      for (final mention in mentions)
        if (mention.end <= prefix)
          mention
        else if (mention.start >= oldEnd)
          mention.shift(delta)
        else if (keptAt != -1 &&
            mention.start >= prefix &&
            mention.end <= oldEnd)
          mention.shift(keptAt),
    ],
  );
}

/// A mention being typed: [trigger] (`@` or `#`) and the [text] after it,
/// spanning [range] up to the caret.
@immutable
class MentionQuery {
  const MentionQuery(this.trigger, this.text, this.range);

  final String trigger;
  final String text;
  final TextRange range;

  @override
  bool operator ==(Object other) =>
      other is MentionQuery &&
      other.trigger == trigger &&
      other.text == text &&
      other.range == range;

  @override
  int get hashCode => Object.hash(trigger, text, range);
}

/// The mention query at the caret of [value]: the word before the caret
/// when it starts with `@` or `#`, as in Cinny. Null inside a selection,
/// for other words, and for words that touch an existing mention.
MentionQuery? mentionQueryOf(
  TextEditingValue value,
  List<ComposerMention> mentions,
) {
  final selection = value.selection;
  final text = value.text;
  if (!selection.isValid ||
      !selection.isCollapsed ||
      selection.baseOffset > text.length) {
    return null;
  }
  final caret = selection.baseOffset;
  var start = caret;
  while (start > 0 && !_isWhitespace(text.codeUnitAt(start - 1))) {
    start--;
  }
  if (start == caret) return null;
  final trigger = text[start];
  if (trigger != '@' && trigger != '#') return null;
  if (mentions.any((mention) => mention.start < caret && mention.end > start)) {
    return null;
  }
  return MentionQuery(
    trigger,
    text.substring(start + 1, caret),
    TextRange(start: start, end: caret),
  );
}

bool _isWhitespace(int codeUnit) =>
    codeUnit == 0x20 ||
    codeUnit == 0x0A ||
    codeUnit == 0x09 ||
    codeUnit == 0x0D ||
    codeUnit == 0xA0;

/// The composer label for a mention of [user]: `@` and their display name
/// in the room, or the user ID when they have none (spec: "use the user's
/// potentially ambiguous display name … If the user does not have a
/// display name, use the user's ID"). Local nicknames stay local.
String userMentionLabel(User user) {
  final displayName = user.displayName?.trim();
  if (displayName == null || displayName.isEmpty) return user.id;
  return displayName.startsWith('@') ? displayName : '@$displayName';
}

/// The composer label (and link target) for a mention of [room]: its
/// canonical alias, else its room ID — the spec's anchor text for rooms.
String roomMentionId(Room room) =>
    room.canonicalAlias.isNotEmpty ? room.canonicalAlias : room.id;

/// Turns the labels older Protea versions (through the SDK's markdown)
/// sent, `@[Display Name]` and `@Name#1234`, into a plain `@Display Name`.
String normalizeMentionLabel(String label) {
  final match = RegExp(
    r'^@(?:\[([^\]]*)\]|([^\s#\[\]]+))(#\d+)?$',
  ).firstMatch(label);
  if (match == null) return label;
  if (match[1] != null) return '@${match[1]}';
  if (match[3] != null) return '@${match[2]}';
  return label;
}

/// Where a `matrix.to` or `matrix:` link points.
sealed class MatrixLink {
  const MatrixLink();
}

class MatrixUserLink extends MatrixLink {
  const MatrixUserLink(this.userId);

  final String userId;
}

class MatrixRoomLink extends MatrixLink {
  const MatrixRoomLink(this.roomIdOrAlias, {this.eventId, this.via = const []});

  /// A room alias (`#…`) or room ID (`!…`).
  final String roomIdOrAlias;

  /// Set for links to a single message.
  final String? eventId;
  final List<String> via;

  bool get isAlias => roomIdOrAlias.startsWith('#');
}

/// Parses a `https://matrix.to/#/…` or `matrix:` URI; null for any other
/// link and for identifiers that don't look like Matrix IDs.
MatrixLink? parseMatrixLink(String? href) {
  if (href == null) return null;
  final uri = Uri.tryParse(href.trim());
  if (uri == null) return null;
  final List<String> parts;
  final String query;
  if (uri.host == 'matrix.to') {
    var fragment = uri.fragment;
    if (fragment.startsWith('/')) fragment = fragment.substring(1);
    final queryStart = fragment.indexOf('?');
    query = queryStart == -1 ? '' : fragment.substring(queryStart + 1);
    if (queryStart != -1) fragment = fragment.substring(0, queryStart);
    try {
      parts = [
        for (final part in fragment.split('/'))
          if (part.isNotEmpty) Uri.decodeComponent(part),
      ];
    } on ArgumentError {
      return null;
    }
  } else if (uri.isScheme('matrix')) {
    query = uri.query;
    final segments = uri.pathSegments;
    if (segments.length < 2) return null;
    final sigil = switch (segments[0]) {
      'u' => '@',
      'r' => '#',
      'roomid' => '!',
      _ => null,
    };
    if (sigil == null) return null;
    parts = [
      '$sigil${segments[1]}',
      if (segments.length >= 4 && segments[2] == 'e') '\$${segments[3]}',
    ];
  } else {
    return null;
  }
  if (parts.isEmpty) return null;
  final id = parts.first;
  final via = query.isEmpty
      ? const <String>[]
      : [
          for (final pair in query.split('&'))
            if (pair.startsWith('via='))
              Uri.decodeQueryComponent(pair.substring(4)),
        ];
  if (id.startsWith('@')) {
    return id.length > 1 && id.contains(':') ? MatrixUserLink(id) : null;
  }
  final isAlias = id.startsWith('#') && id.contains(':');
  final isRoomId = id.startsWith('!') && id.length > 1;
  if (!isAlias && !isRoomId) return null;
  final eventId = parts.length > 1 && parts[1].startsWith('\$')
      ? parts[1]
      : null;
  return MatrixRoomLink(id, eventId: eventId, via: via);
}

/// The user ID a `matrix.to` or `matrix:` user link points at, or null.
String? mentionUserId(String? href) => switch (parseMatrixLink(href)) {
  MatrixUserLink(:final userId) => userId,
  _ => null,
};

/// The `matrix.to` link for [identifier] (user ID, alias or room ID).
String matrixToUrl(String identifier, {List<String> via = const []}) {
  final query = via.isEmpty
      ? ''
      : '?${via.map((server) => 'via=${Uri.encodeQueryComponent(server)}').join('&')}';
  return 'https://matrix.to/#/${Uri.encodeFull(identifier)}$query';
}

/// A joined room for a room link's alias or ID, if there is one.
Room? joinedRoomFor(Client client, String roomIdOrAlias) {
  if (!roomIdOrAlias.startsWith('#')) {
    final room = client.getRoomById(RoomId(roomIdOrAlias));
    return room?.membership == Membership.join ? room : null;
  }
  for (final room in client.rooms) {
    if (room.membership != Membership.join) continue;
    if (room.canonicalAlias == roomIdOrAlias) return room;
    final alternatives = room
        .getState(EventTypes.RoomCanonicalAlias)
        ?.content
        .tryGetList<String>('alt_aliases');
    if (alternatives?.contains(roomIdOrAlias) ?? false) return room;
  }
  return null;
}
