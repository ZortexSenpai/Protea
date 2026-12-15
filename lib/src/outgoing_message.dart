// Builds the content of outgoing text messages from composer content, the
// way Cinny does: the composer's mentions become matrix.to links and the
// m.mentions list directly, instead of the SDK's sendTextEvent guessing
// them from display names in the text.
import 'dart:convert';

import 'package:html/parser.dart' as html_parser;
import 'package:matrix/matrix.dart';
// The SDK's markdown (spoilers, emotes, LaTeX, pills) is only reachable
// through sendTextEvent, which builds the whole event itself.
// ignore: implementation_imports
import 'package:matrix/src/utils/markdown.dart' as sdk;

import 'commands.dart';
import 'emoji_shortcodes.dart';
import 'mentions.dart';

// Mentions stand in the markdown source as private-use placeholders, so
// markdown can't mangle their labels and they are easy to find afterwards.
const _tokenStart = '';
const _tokenEnd = '';
final _tokenPattern = RegExp('$_tokenStart(\\d+)$_tokenEnd');

const _htmlAttrEscape = HtmlEscape(HtmlEscapeMode.attribute);

/// The content of an `m.room.message` with [content] as its text.
///
/// Mentions become links in `formatted_body` (`<a href="https://matrix.to/
/// #/@alice:example.org">@Alice</a>`) with their label in `body`, and the
/// mentioned users go into `m.mentions`, which is always included — even
/// empty — so servers with the old body-matching push rules don't notify
/// anyone by accident. User links typed out in full (`@alice:example.org`,
/// which markdown turns into links) count as mentions too: whatever shows
/// as a pill notifies. Mentions inside code stay plain text.
///
/// [replyTo]'s sender is mentioned when [pingReplySender] is set, unless
/// that is the own user; [extraMentions] are added as they are (an edit's
/// mentions that have no text of their own, like a reply's).
///
/// [suffix] is appended after a space as literal text, outside markdown.
Map<String, Object?> buildMessageContent(
  Room room,
  ComposerContent content, {
  String msgtype = MessageTypes.Text,
  bool markdown = true,
  String suffix = '',
  Event? replyTo,
  bool pingReplySender = true,
  Iterable<String> extraMentions = const [],
}) {
  final client = room.client;
  final text = content.text;
  final tokens = <({String label, ComposerMention? mention})>[];
  final source = StringBuffer();
  var position = 0;
  for (final mention in content.mentions) {
    source.write(text.substring(position, mention.start));
    source.write('$_tokenStart${tokens.length}$_tokenEnd');
    tokens.add((
      label: text.substring(mention.start, mention.end),
      mention: mention,
    ));
    position = mention.end;
  }
  source.write(text.substring(position));
  if (suffix.isNotEmpty) {
    if (text.isNotEmpty) source.write(' ');
    source.write('$_tokenStart${tokens.length}$_tokenEnd');
    tokens.add((label: suffix, mention: null));
  }
  final withEmoji = replaceEmojiShortcodes(source.toString());

  final body = withEmoji.replaceAllMapped(
    _tokenPattern,
    (match) => tokens[int.parse(match[1]!)].label,
  );

  final userIds = <String>{};
  var everyone = false;
  final rendered = markdown
      ? sdk.markdown(
          withEmoji,
          getEmotePacks: () => room.getImagePacksFlat(ImagePackUsage.emoticon),
          convertLinebreaks: client.convertLinebreaksInFormatting,
          enableLatex: client.enableLatexMarkdown,
        )
      : const HtmlEscape().convert(withEmoji).replaceAll('\n', '<br/>');
  final html = _replaceTokens(rendered, (index, inCode) {
    final (:label, :mention) = tokens[index];
    final escaped = const HtmlEscape().convert(label);
    if (mention == null || inCode) return escaped;
    switch (mention.kind) {
      case MentionKind.user:
        userIds.add(mention.id);
        return '<a href="${_htmlAttrEscape.convert(matrixToUrl(mention.id))}">$escaped</a>';
      case MentionKind.room:
        final via = mention.id.startsWith('!')
            ? [?client.userID?.domain]
            : const <String>[];
        return '<a href="${_htmlAttrEscape.convert(matrixToUrl(mention.id, via: via))}">$escaped</a>';
      case MentionKind.everyone:
        everyone = true;
        return escaped;
    }
  });
  // Links markdown made itself: typed-out user IDs and markdown links.
  for (final match in RegExp(r'<a href="([^"]*)"').allMatches(html)) {
    final userId = mentionUserId(_unescapeHtml(match[1]!));
    if (userId != null) userIds.add(userId);
  }

  userIds.addAll(extraMentions);
  if (replyTo != null && pingReplySender) userIds.add(replyTo.senderId);
  // "Users should not add their own Matrix ID to the m.mentions property."
  userIds.remove(client.userID);

  return {
    'msgtype': msgtype,
    'body': body,
    // Formatted whenever it differs from the body, and for @room so that
    // it can render as a pill.
    if (everyone || _differsFromBody(html, body)) ...{
      'format': 'org.matrix.custom.html',
      'formatted_body': html,
    },
    'm.mentions': {
      if (userIds.isNotEmpty) 'user_ids': userIds.toList(),
      if (everyone) 'room': true,
    },
  };
}

/// Replaces the mention placeholders in [html] with [replace]'s result,
/// telling it whether the placeholder sits inside code.
String _replaceTokens(
  String html,
  String Function(int index, bool inCode) replace,
) {
  var codeDepth = 0;
  return html.replaceAllMapped(
    RegExp('<(/?)(code|pre)\\b[^>]*>|$_tokenStart(\\d+)$_tokenEnd'),
    (match) {
      final index = match[3];
      if (index == null) {
        codeDepth += match[1]!.isEmpty ? 1 : -1;
        return match[0]!;
      }
      return replace(int.parse(index), codeDepth > 0);
    },
  );
}

/// Whether [html] says more than [body]: any markup besides line breaks,
/// or different text.
bool _differsFromBody(String html, String body) {
  final plain = html.replaceAll(RegExp(r'<br ?/?>\n?'), '\n');
  if (plain.contains('<')) return true;
  return _unescapeHtml(plain) != body;
}

String _unescapeHtml(String text) =>
    text.contains('&') ? html_parser.parseFragment(text).text ?? text : text;

/// The content of an edit replacing [original] with [newContent], where
/// [current] is the version shown so far (the latest edit, or [original]).
///
/// As the spec asks, `m.new_content` holds all mentions of the new
/// version while the top-level `m.mentions` holds only those this edit
/// adds, so an edit doesn't notify everyone mentioned again.
Map<String, Object?> buildEditContent({
  required Event original,
  required Event current,
  required Map<String, Object?> newContent,
}) {
  final (userIds: previousUsers, room: previousRoom) = _mentionsOf(
    current.content,
  );
  final (userIds: users, room: everyone) = _mentionsOf(newContent);
  final added = users.where((id) => !previousUsers.contains(id)).toList();
  final formatted = newContent['formatted_body'];
  return {
    'msgtype': newContent['msgtype'],
    'body': '* ${newContent['body']}',
    if (formatted is String) ...{
      'format': 'org.matrix.custom.html',
      'formatted_body': '* $formatted',
    },
    'm.mentions': {
      if (added.isNotEmpty) 'user_ids': added,
      if (everyone && !previousRoom) 'room': true,
    },
    'm.new_content': newContent,
    'm.relates_to': {
      'rel_type': RelationshipTypes.edit,
      'event_id': original.eventId,
    },
  };
}

({List<String> userIds, bool room}) _mentionsOf(Map<String, Object?> content) {
  final mentions = content['m.mentions'];
  if (mentions is! Map) return (userIds: const [], room: false);
  final userIds = mentions['user_ids'];
  return (
    userIds: [
      if (userIds is List)
        for (final id in userIds)
          if (id is String) id,
    ],
    room: mentions['room'] == true,
  );
}

/// The users [event] mentions without linking them in its text, such as
/// the sender of the message it replies to. An edit can't touch these
/// through the text, so it keeps them, as Cinny does.
List<String> silentMentions(Event event) {
  final linked = {
    for (final anchor in _anchorsOf(_formattedBody(event)))
      if (anchor.link case MatrixUserLink(:final userId)) userId,
  };
  return [
    for (final id in _mentionsOf(event.content).userIds)
      if (!linked.contains(id)) id,
  ];
}

/// [event]'s `formatted_body` without the rich reply fallback, or null.
String? _formattedBody(Event event) {
  if (event.content['format'] != 'org.matrix.custom.html') return null;
  final formatted = event.content['formatted_body'];
  if (formatted is! String) return null;
  return formatted.replaceFirst(
    RegExp(r'<mx-reply>.*?</mx-reply>', dotAll: true),
    '',
  );
}

List<({MatrixLink link, String text})> _anchorsOf(String? html) {
  if (html == null || !html.contains('<a')) return const [];
  return [
    for (final element in html_parser.parseFragment(html).querySelectorAll('a'))
      if (parseMatrixLink(element.attributes['href']) case final link?)
        (link: link, text: element.text),
  ];
}

/// The composer content for editing [event], the version of a message
/// shown now: its body (the markdown it was written in, when Protea sent
/// it) with the links of its formatted body turned back into mentions.
///
/// A link is found in the body by its text, or else by its target (Cinny
/// puts user IDs in the body); labels older Protea versions sent as
/// `@[Name]` come back as `@Name`. Pass [isReply] for replies, whose body
/// may start with a quoted fallback of the replied-to message.
ComposerContent composerContentOf(Event event, {bool isReply = false}) {
  final formatted = _formattedBody(event);
  var body = event.content.tryGet<String>('body') ?? '';
  final rawFormatted = event.content.tryGet<String>('formatted_body') ?? '';
  if (isReply &&
      (rawFormatted.contains('<mx-reply>') || body.startsWith('> <'))) {
    body = _stripReplyFallback(body);
  }

  final text = StringBuffer();
  final mentions = <ComposerMention>[];
  var position = 0;
  for (final (:link, text: linkText) in _anchorsOf(formatted)) {
    final (kind, id) = switch (link) {
      MatrixUserLink(:final userId) => (MentionKind.user, userId),
      MatrixRoomLink(eventId: null) when linkText.trim() == '@room' => (
        MentionKind.everyone,
        everyoneMentionId,
      ),
      MatrixRoomLink(eventId: null, :final roomIdOrAlias) => (
        MentionKind.room,
        roomIdOrAlias,
      ),
      // Links to messages stay plain links.
      MatrixRoomLink() => (null, ''),
    };
    if (kind == null) continue;
    final trimmed = linkText.trim();
    var at = trimmed.isEmpty ? -1 : body.indexOf(trimmed, position);
    var length = trimmed.length;
    if (at == -1) {
      at = body.indexOf(id, position);
      length = id.length;
    }
    if (at == -1) continue;
    final label = trimmed.isEmpty ? id : normalizeMentionLabel(trimmed);
    text.write(body.substring(position, at));
    mentions.add(
      ComposerMention(
        kind: kind,
        id: id,
        start: text.length,
        end: text.length + label.length,
      ),
    );
    text.write(label);
    position = at + length;
  }
  text.write(body.substring(position));

  // An @room is plain text in the message; m.mentions says whether it is
  // meant.
  final result = text.toString();
  if (_mentionsOf(event.content).room) {
    for (final match in RegExp(r'(?<![\w@])@room(?!\w)').allMatches(result)) {
      if (mentions.any((m) => m.start < match.end && m.end > match.start)) {
        continue;
      }
      mentions.add(
        ComposerMention(
          kind: MentionKind.everyone,
          id: everyoneMentionId,
          start: match.start,
          end: match.end,
        ),
      );
    }
  }
  return ComposerContent(result, mentions);
}

/// Strips the quoted lines a rich reply fallback puts before the body.
String _stripReplyFallback(String body) {
  final lines = body.split('\n');
  var i = 0;
  while (i < lines.length && lines[i].startsWith('>')) {
    i++;
  }
  if (i < lines.length && lines[i].isEmpty) i++;
  return lines.sublist(i).join('\n');
}

/// Sends composer [content] to [room], running slash commands.
///
/// Commands that post text — `/me`, `/plain` and the kaomoji ones — and
/// plain messages are built by [buildMessageContent], so mentions work in
/// them; `//` escapes a leading slash. Every other command runs through
/// the SDK.
Future<String?> sendComposerContent(
  Room room,
  ComposerContent content, {
  Event? replyTo,
  bool pingReplySender = true,
  EventId? threadRootEventId,
  EventId? threadLastEventId,
}) async {
  final text = content.text;
  var message = content;
  var msgtype = MessageTypes.Text;
  var markdown = true;
  var suffix = '';
  if (text.startsWith('//')) {
    message = content.substring(1);
  } else if (text.startsWith('/')) {
    final match = RegExp(r'^/(\S+)(?:\s|$)').firstMatch(text);
    final command = match?[1]!.toLowerCase();
    final args = match == null ? content : content.substring(match.end).trim();
    switch (command) {
      case 'me':
        msgtype = MessageTypes.Emote;
        message = args;
      case 'plain':
        markdown = false;
        message = args;
      case final name? when kaomojiCommands.containsKey(name):
        suffix = kaomojiCommands[name]!;
        message = args;
      default:
        return room.sendTextEvent(
          replaceEmojiShortcodes(text),
          inReplyTo: replyTo,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
        );
    }
  }
  if (message.text.isEmpty && suffix.isEmpty) return null;
  return room.sendEvent(
    buildMessageContent(
      room,
      message,
      msgtype: msgtype,
      markdown: markdown,
      suffix: suffix,
      replyTo: replyTo,
      pingReplySender: pingReplySender,
    ),
    inReplyTo: replyTo,
    threadRootEventId: threadRootEventId,
    threadLastEventId: threadLastEventId,
  );
}
