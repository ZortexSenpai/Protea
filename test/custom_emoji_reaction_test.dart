// Custom emoji reactions (MSC4027) carry an mxc:// URI as the reaction key;
// the chip must render the emote image, not the raw URI text. Some clients
// send a bare ":shortcode:" key instead, which shows the image its sender
// used under that name before.
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/l10n/generated/app_localizations.dart';
import 'package:protea/src/pages/room_page.dart';
import 'package:protea/src/settings.dart';
import 'package:protea/src/widgets/html_message.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_client.dart';

const _emoteUri = 'mxc://fake/animated_emote';

MatrixEvent _message(String body, String eventId, int ts) => MatrixEvent(
  type: 'm.room.message',
  content: {'msgtype': 'm.text', 'body': body},
  senderId: fakeUserId,
  eventId: EventId(eventId),
  originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
);

MatrixEvent _reaction(
  String key,
  String eventId,
  int ts, {
  String? shortcode,
  String? beeperShortcode,
  String sender = '@reader:fake',
  String target = '\$target',
}) => MatrixEvent(
  type: 'm.reaction',
  content: {
    'm.relates_to': {
      'rel_type': 'm.annotation',
      'event_id': target,
      'key': key,
    },
    'shortcode': ?shortcode,
    'com.beeper.reaction.shortcode': ?beeperShortcode,
  },
  senderId: UserId(sender),
  eventId: EventId(eventId),
  originServerTs: DateTime.fromMillisecondsSinceEpoch(ts),
);

/// Shows the room page for `!room0:fake` after syncing [events] into it.
Future<Client> _openRoom(WidgetTester tester, List<MatrixEvent> events) async {
  SharedPreferences.setMockInitialValues({});
  late final Client client;
  late final AppSettings settings;
  await tester.runAsync(() async {
    client = await buildFakeClient();
    await client.handleSync(
      SyncUpdate(
        nextBatch: 'b1',
        rooms: RoomsUpdate(
          join: {
            '!room0:fake': JoinedRoomUpdate(
              timeline: TimelineUpdate(events: events),
            ),
          },
        ),
      ),
    );
    settings = await AppSettings.load();
  });

  final room = client.getRoomById(RoomId('!room0:fake'))!;
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => SettingsScope(
        settings: settings,
        child: child ?? const SizedBox.shrink(),
      ),
      home: RoomPage(room: room),
    ),
  );
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 50));
  }
  return client;
}

/// Drains in-flight SDK work before the harness checks for stray timers.
Future<void> _closeRoom(WidgetTester tester, Client client) async {
  await tester.pumpWidget(const SizedBox.shrink());
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(seconds: 1));
  }
  await tester.pump(const Duration(seconds: 31));
  await tester.runAsync(() => client.dispose(closeDatabase: false));
}

void main() {
  testWidgets('custom emoji reaction renders as image, not raw mxc text', (
    tester,
  ) async {
    final client = await _openRoom(tester, [
      _message('reacted message', '\$target', 1700000000000),
      _reaction('👍', '\$unicodeReaction', 1700000060000),
      _reaction(
        _emoteUri,
        '\$customReaction',
        1700000070000,
        shortcode: ':partyparrot:',
      ),
    ]);
    expect(find.text('reacted message'), findsOneWidget);

    // The unicode reaction chip still renders key and count as text.
    expect(find.text('👍 1'), findsOneWidget);

    // The custom emoji chip shows the emote image and its own count — the
    // raw mxc:// URI never appears as text anywhere.
    final emote = tester.widget<InlineEmote>(find.byType(InlineEmote));
    expect(emote.uri, Uri.parse(_emoteUri));
    expect(emote.name, ':partyparrot:');
    expect(find.text('1'), findsOneWidget);
    expect(find.textContaining('mxc://'), findsNothing);

    // The emote is fetched as the original file — thumbnailing would lose
    // the animation (Synapse ignores MSC2705's animated flag).
    expect(
      FakeMatrixApi.calledEndpoints.keys,
      contains('/client/v1/media/download/fake/animated_emote'),
    );

    // Hovering a reaction chip shows the click cursor. This needs an
    // explicit cursor on the chip's InkWell — its default resolves to
    // the plain arrow on desktop — and the chips excluded from the
    // page's SelectionArea so selectable text can't override it.
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await gesture.addPointer(location: tester.getCenter(find.text('👍 1')));
    await tester.pump();
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );
    await gesture.removePointer();
    await tester.pump();

    // Joining the custom emoji reaction passes its shortcode on (MSC4027),
    // so other clients can label the image.
    FakeMatrixApi.calledEndpoints.clear();
    await tester.tap(find.byType(InlineEmote));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    final sent = FakeMatrixApi.calledEndpoints.entries
        .where((e) => e.key.contains('/send/m.reaction/'))
        .expand((e) => e.value)
        .single;
    final content = jsonDecode(sent as String) as Map<String, Object?>;
    expect((content['m.relates_to']! as Map)['key'], _emoteUri);
    expect(content['shortcode'], ':partyparrot:');
    expect(content['com.beeper.reaction.shortcode'], ':partyparrot:');

    await _closeRoom(tester, client);
  });

  testWidgets('a bare :shortcode: reaction shows its sender\'s emote', (
    tester,
  ) async {
    final client = await _openRoom(tester, [
      // Lukas once reacted with the emote properly, to a message that is
      // not loaded here…
      _reaction(
        'mxc://fake/stressed_cat',
        '\$earlier',
        1690000000000,
        beeperShortcode: ':stressed_cat:',
        sender: '@lukas:fake',
        target: '\$elsewhere',
      ),
      _message('reacted message', '\$target', 1700000000000),
      // …then by its shortcode alone, which others joined.
      _reaction(
        ':stressed_cat:',
        '\$bare1',
        1700000060000,
        sender: '@lukas:fake',
      ),
      _reaction(':stressed_cat:', '\$bare2', 1700000070000),
      _reaction(':unheard_of:', '\$bare3', 1700000080000),
    ]);

    final emote = tester.widget<InlineEmote>(find.byType(InlineEmote));
    expect(emote.uri, Uri.parse('mxc://fake/stressed_cat'));
    expect(emote.name, ':stressed_cat:');
    expect(find.text('2'), findsOneWidget);
    expect(find.text(':stressed_cat:'), findsNothing);
    // With nothing to go by, the shortcode stays text.
    expect(find.text(':unheard_of:'), findsOneWidget);

    await _closeRoom(tester, client);
  });
}
