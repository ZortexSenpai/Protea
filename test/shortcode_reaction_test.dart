// A reaction whose key is a bare ":shortcode:" carries no image. Protea
// guesses it from the image the reacting users used under that name
// before, then from the viewer's own packs, then from anyone's use.
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/src/reactions.dart';

import 'fake_client.dart';

const _lukas = '@lukas:fake';
const _bob = '@bob:fake';

var _eventCounter = 0;

MatrixEvent _event(
  String type,
  String sender,
  int ts,
  Map<String, Object?> content,
) => MatrixEvent(
  type: type,
  content: content,
  senderId: UserId(sender),
  eventId: EventId('\$e${_eventCounter++}'),
  originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
);

MatrixEvent _emoteMessage(String sender, int ts, String img) =>
    _event(EventTypes.Message, sender, ts, {
      'msgtype': MessageTypes.Text,
      'body': 'emote',
      'format': 'org.matrix.custom.html',
      'formatted_body': img,
    });

void main() {
  late Client client;
  late Room room;

  setUpAll(() async {
    client = await buildFakeClient();
    await client.handleSync(
      SyncUpdate(
        nextBatch: 'shortcodes',
        accountData: [
          BasicEvent(
            type: 'im.ponies.user_emotes',
            content: {
              'images': {
                'shared': {'url': 'mxc://fake/viewer_shared'},
              },
            },
          ),
        ],
        rooms: RoomsUpdate(
          join: {
            '!room0:fake': JoinedRoomUpdate(
              timeline: TimelineUpdate(
                events: [
                  // Lukas reacted with :shared: properly once (MSC4027)…
                  _event(EventTypes.Reaction, _lukas, 1000, {
                    'm.relates_to': {
                      'rel_type': 'm.annotation',
                      'event_id': '\$old',
                      'key': 'mxc://fake/lukas_shared',
                    },
                    'com.beeper.reaction.shortcode': ':shared:',
                  }),
                  // …and Bob used another :shared: since.
                  _emoteMessage(
                    _bob,
                    2000,
                    '<img data-mx-emoticon src="mxc://fake/bob_shared" '
                    'alt=":shared:" title=":shared:" height="32" />',
                  ),
                  // Cinny-style emote, its alt without colons.
                  _emoteMessage(
                    _lukas,
                    1000,
                    '<img data-mx-emoticon="" '
                    'src="mxc://fake/lukas_inline" alt="inline">',
                  ),
                  // A sticker as Protea sends it, named by its shortcode.
                  _event(EventTypes.Sticker, _lukas, 1000, {
                    'body': 'stuck',
                    'url': 'mxc://fake/lukas_sticker',
                    'info': <String, Object?>{},
                  }),
                  _emoteMessage(
                    _bob,
                    1000,
                    '<img data-mx-emoticon src="mxc://fake/bob_anyone" '
                    'alt=":anyone:" />',
                  ),
                  // An image that is no emote doesn't count.
                  _emoteMessage(
                    _bob,
                    1000,
                    '<img src="mxc://fake/bob_picture" alt=":picture:" />',
                  ),
                ],
              ),
            ),
          },
        ),
      ),
    );
    room = client.getRoomById(RoomId('!room0:fake'))!;
  });

  tearDownAll(() => client.dispose(closeDatabase: false));

  Future<String?> resolve(String key, Set<String> reactors) async =>
      (await resolveShortcodeReaction(room, key, reactors))?.toString();

  test('a reactor\'s own earlier use wins', () async {
    // Over Bob's newer use and over the viewer's own pack.
    expect(await resolve(':shared:', {_lukas}), 'mxc://fake/lukas_shared');
  });

  test('without one, the viewer\'s pack beats anyone\'s use', () async {
    expect(
      await resolve(':shared:', {'@carol:fake'}),
      'mxc://fake/viewer_shared',
    );
  });

  test('inline emotes and stickers count as uses', () async {
    expect(await resolve(':inline:', {_lukas}), 'mxc://fake/lukas_inline');
    expect(await resolve(':stuck:', {_lukas}), 'mxc://fake/lukas_sticker');
  });

  test('anyone\'s use is the last resort', () async {
    expect(await resolve(':anyone:', {'@carol:fake'}), 'mxc://fake/bob_anyone');
  });

  test('nothing to go by, or no shortcode, stays unresolved', () async {
    expect(await resolve(':nowhere:', {_lukas}), isNull);
    expect(await resolve(':picture:', {_bob}), isNull);
    expect(await resolve('👍', {_lukas}), isNull);
    expect(isShortcodeReactionKey(':stressed_cat:'), isTrue);
    expect(isShortcodeReactionKey('👍'), isFalse);
    expect(isShortcodeReactionKey('mxc://fake/x'), isFalse);
  });
}
