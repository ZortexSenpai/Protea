import 'dart:convert';

import 'package:html/parser.dart' as html_parser;
import 'package:matrix/matrix.dart';

/// An emote token as typed in the composer, `:name:` or `:pack~name:`: the
/// syntax the SDK's markdown resolves in messages.
final _emoteToken = RegExp(r'^:(?:([-\w]+)~)?([-\w]+):$');

/// Whether the reaction [key] is a bare shortcode (`:name:`) rather than an
/// emoji or an image. Some clients (the SDK's /react among them) send a
/// custom emoji they cannot resolve this way, naming it without its image.
bool isShortcodeReactionKey(String key) => _emoteToken.hasMatch(key);

/// One use of a custom emoji image under a shortcode: who used it, which
/// image, and when.
typedef _Sighting = ({String sender, Uri url, int ts});

/// Per client, the sightings found for each shortcode, newest first.
final _sightingsCache = Expando<Map<String, Future<List<_Sighting>>>>();

/// The image a shortcode reaction [key] (see [isShortcodeReactionKey])
/// most likely stands for, or null when nothing suggests one.
///
/// Such a reaction carries no image, so this guesses. The best guess is the
/// image one of the [reactors] used under that shortcode before: in a
/// custom emoji reaction, an inline emote or a sticker. Their emote is
/// usually from their own pack, which no one else can read. Failing that,
/// the image the viewer's own packs have under the name, then the one
/// anyone else used most recently.
Future<Uri?> resolveShortcodeReaction(
  Room room,
  String key,
  Set<String> reactors,
) async {
  final match = _emoteToken.firstMatch(key);
  if (match == null) return null;
  final name = match[2]!;
  final cache = _sightingsCache[room.client] ??= {};
  final sightings = await (cache[name] ??= _findSightings(room.client, name));
  return sightings
          .where((sighting) => reactors.contains(sighting.sender))
          .firstOrNull
          ?.url ??
      resolveReactionEmote(room, key)?.url ??
      sightings.firstOrNull?.url;
}

/// Every stored event using an image under the shortcode [name], newest
/// first. Searches the SDK's event table directly: its API reads one room
/// at a time, and the sightings that matter are often in other rooms.
Future<List<_Sighting>> _findSightings(Client client, String name) async {
  final database = client.database;
  final db = database is MatrixSdkDatabase ? database.database : null;
  if (db == null) return const [];
  try {
    final rows = await db.rawQuery(
      'SELECT v FROM box_events '
      "WHERE instr(v, ?) > 0 AND instr(v, 'mxc://') > 0 "
      'ORDER BY rowid DESC LIMIT 1000',
      [name],
    );
    final sightings = <_Sighting>[
      for (final row in rows)
        if (row['v'] case final String raw)
          if (jsonDecode(raw) case final Map<String, Object?> event)
            ..._sightingsIn(event, name),
    ];
    sightings.sort((a, b) => b.ts.compareTo(a.ts));
    return sightings;
  } catch (e, s) {
    Logs().w('Could not look up the custom emoji :$name:', e, s);
    return const [];
  }
}

/// The images [event] uses under the shortcode [name].
Iterable<_Sighting> _sightingsIn(
  Map<String, Object?> event,
  String name,
) sync* {
  if (event case {
    'sender': final String sender,
    'origin_server_ts': final int ts,
    'content': final Map<String, Object?> content,
  }) {
    // Shortcodes come with and without colons.
    bool named(Object? code) =>
        code is String && (code == name || code == ':$name:');
    Iterable<_Sighting> image(Object? url) sync* {
      final uri = url is String ? Uri.tryParse(url) : null;
      if (uri != null && uri.isScheme('mxc')) {
        yield (sender: sender, url: uri, ts: ts);
      }
    }

    switch (event['type']) {
      case EventTypes.Reaction:
        if (named(content['shortcode']) ||
            named(content['com.beeper.reaction.shortcode'])) {
          yield* image(
            content.tryGetMap<String, Object?>('m.relates_to')?['key'],
          );
        }
      case EventTypes.Sticker:
        if (named(content['body'])) yield* image(content['url']);
      case EventTypes.Message:
        final html = content['formatted_body'];
        if (html is! String) return;
        for (final img
            in html_parser.parseFragment(html).querySelectorAll('img')) {
          final attributes = img.attributes;
          if (attributes.containsKey('data-mx-emoticon') &&
              named(attributes['alt'] ?? attributes['title'])) {
            yield* image(attributes['src']);
          }
        }
    }
  }
}

/// A custom emoji to react with: its image and the `:name:` shortcode
/// MSC4027 sends alongside it.
typedef ReactionEmote = ({Uri url, String shortcode});

/// The image [token] names in [room]'s image packs (MSC2545), or null when
/// [token] is no emote token or no pack has it.
///
/// Emote images win over stickers of the same name, but a sticker still
/// resolves: Protea keeps stickers in the user's pack marked sticker-only,
/// and reacting with one must send its image. The SDK's /react looked at
/// emotes only and sent the bare `:name:` text instead, which no client
/// renders as the image.
ReactionEmote? resolveReactionEmote(Room room, String token) {
  final match = _emoteToken.firstMatch(token);
  if (match == null) return null;
  final pack = match[1];
  final name = match[2]!;
  for (final usage in [ImagePackUsage.emoticon, null]) {
    final packs = room.getImagePacksFlat(usage);
    final url = pack != null
        ? (packs[pack]?[name])
        : packs.values.map((images) => images[name]).nonNulls.firstOrNull;
    final uri = url == null ? null : Uri.tryParse(url);
    if (uri != null && uri.isScheme('mxc')) {
      return (url: uri, shortcode: ':$name:');
    }
  }
  return null;
}

/// The shortcode naming a custom emoji reaction (MSC4027), from the first
/// of [reactions] that carries one: the stable `shortcode` field, else the
/// unstable `com.beeper.reaction.shortcode`. Empty when none does.
String reactionShortcode(Iterable<Event> reactions) {
  for (final reaction in reactions) {
    final code =
        reaction.content.tryGet<String>('shortcode') ??
        reaction.content.tryGet<String>('com.beeper.reaction.shortcode');
    if (code != null && code.isNotEmpty) return code;
  }
  return '';
}

/// Reacts to [eventId] with [key]. A custom emoji key (an `mxc://` URI)
/// carries its [shortcode] as MSC4027 asks, under the stable field name
/// and the unstable one other clients read, so they can label the image.
Future<EventId?> sendReaction(
  Room room,
  EventId eventId,
  String key, {
  String shortcode = '',
}) {
  final custom = Uri.tryParse(key)?.isScheme('mxc') ?? false;
  return room.sendEvent({
    'm.relates_to': {
      'rel_type': RelationshipTypes.reaction,
      'event_id': eventId,
      'key': key,
    },
    if (custom && shortcode.isNotEmpty) ...{
      'shortcode': shortcode,
      'com.beeper.reaction.shortcode': shortcode,
    },
  }, type: EventTypes.Reaction);
}
