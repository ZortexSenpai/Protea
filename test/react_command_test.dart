// /react resolves a custom emoji shortcode to its image and sends it the
// way MSC4027 describes (mxc:// key plus shortcode) — stickers included,
// which the SDK's own /react sent as the bare text ":name:".
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/src/commands.dart';
import 'package:protea/src/reactions.dart';

import 'fake_client.dart';

// FakeMatrixApi only answers sends in its own room.
const _roomId = RoomId('!1234:fakeServer.notExisting');

void main() {
  late Client client;
  late Room room;
  late Event target;

  setUpAll(() async {
    client = await buildFakeClient();
    registerProteaCommands(client);
    await client.handleSync(
      SyncUpdate(
        nextBatch: 'react',
        accountData: [
          BasicEvent(
            type: 'im.ponies.user_emotes',
            content: {
              'pack': {'display_name': 'Mine'},
              'images': {
                // A sticker as Protea's sticker picker saves it.
                'stressed_cat': {
                  'url': 'mxc://fake/stressed_cat',
                  'usage': ['sticker'],
                },
                'partyparrot': {'url': 'mxc://fake/partyparrot'},
              },
            },
          ),
        ],
        rooms: RoomsUpdate(
          join: {
            _roomId.toString(): JoinedRoomUpdate(
              timeline: TimelineUpdate(
                events: [
                  MatrixEvent(
                    type: EventTypes.Message,
                    content: {'msgtype': MessageTypes.Text, 'body': 'hi'},
                    senderId: UserId('@alice:fake'),
                    eventId: EventId('\$target'),
                    originServerTs: DateTime.fromMillisecondsSinceEpoch(0),
                  ),
                ],
              ),
            ),
          },
        ),
      ),
    );
    room = client.getRoomById(_roomId)!;
    target = (await room.getEventById(EventId('\$target')))!;
  });

  tearDownAll(() => client.dispose(closeDatabase: false));

  /// Runs `/react <reaction>` in reply to the target message and returns
  /// the content of the reaction event it sent.
  Future<Map<String, Object?>> react(String reaction) async {
    FakeMatrixApi.calledEndpoints.clear();
    await client.parseAndRunCommand(
      room,
      '/react $reaction',
      inReplyTo: target,
    );
    final sent = FakeMatrixApi.calledEndpoints.entries
        .where((e) => e.key.contains('/send/m.reaction/'))
        .expand((e) => e.value)
        .single;
    return jsonDecode(sent as String) as Map<String, Object?>;
  }

  test('a sticker-only shortcode reacts with the image', () async {
    expect(await react(':stressed_cat:'), {
      'm.relates_to': {
        'rel_type': 'm.annotation',
        'event_id': '\$target',
        'key': 'mxc://fake/stressed_cat',
      },
      'shortcode': ':stressed_cat:',
      'com.beeper.reaction.shortcode': ':stressed_cat:',
    });
  });

  test('a pack-qualified emote shortcode reacts with the image', () async {
    final content = await react(':user~partyparrot:');
    expect((content['m.relates_to'] as Map)['key'], 'mxc://fake/partyparrot');
    expect(content['shortcode'], ':partyparrot:');
  });

  test('unicode and unknown shortcodes stay text reactions', () async {
    for (final key in ['👍', ':nosuchemote:']) {
      expect(await react(key), {
        'm.relates_to': {
          'rel_type': 'm.annotation',
          'event_id': '\$target',
          'key': key,
        },
      });
    }
  });

  test('reactionShortcode reads the stable field, then the unstable', () {
    Event reaction(Map<String, Object?> extra) => Event.fromJson({
      'type': EventTypes.Reaction,
      'event_id': '\$r',
      'sender': '@bob:fake',
      'origin_server_ts': 0,
      'content': {
        'm.relates_to': {
          'rel_type': 'm.annotation',
          'event_id': '\$target',
          'key': 'mxc://fake/partyparrot',
        },
        ...extra,
      },
    }, room);

    expect(reactionShortcode([reaction({})]), '');
    expect(
      reactionShortcode([
        reaction({}),
        reaction({'com.beeper.reaction.shortcode': ':beeper:'}),
      ]),
      ':beeper:',
    );
    expect(
      reactionShortcode([
        reaction({
          'shortcode': 'stable',
          'com.beeper.reaction.shortcode': ':beeper:',
        }),
      ]),
      'stable',
    );
  });
}
