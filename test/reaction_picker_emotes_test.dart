// The reaction picker offers the room's custom emotes, and picking one
// reacts with its image the way MSC4027 describes (mxc:// key plus
// shortcode), not with the shortcode text.
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/l10n/generated/app_localizations.dart';
import 'package:protea/src/pages/room_page.dart';
import 'package:protea/src/settings.dart';
import 'package:protea/src/widgets/emoji_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_client.dart';

void main() {
  testWidgets('picking a custom emote reacts with its image', (tester) async {
    SharedPreferences.setMockInitialValues({});
    late final Client client;
    late final AppSettings settings;
    await tester.runAsync(() async {
      client = await buildFakeClient();
      await client.handleSync(
        SyncUpdate(
          nextBatch: 'b1',
          accountData: [
            BasicEvent(
              type: 'im.ponies.user_emotes',
              content: {
                'pack': {'display_name': 'Mine'},
                'images': {
                  'partyparrot': {
                    'url': 'mxc://fake/partyparrot',
                    'usage': ['emoticon'],
                  },
                  // Shares its name with the unicode :cat: — the picker
                  // qualifies it with the pack.
                  'cat': {
                    'url': 'mxc://fake/cat',
                    'usage': ['emoticon'],
                  },
                  // Stickers are not emoji: not offered as reactions.
                  'stressed_cat': {
                    'url': 'mxc://fake/stressed_cat',
                    'usage': ['sticker'],
                  },
                },
              },
            ),
          ],
          rooms: RoomsUpdate(
            join: {
              '!room0:fake': JoinedRoomUpdate(
                timeline: TimelineUpdate(
                  events: [
                    MatrixEvent(
                      type: 'm.room.message',
                      content: {'msgtype': 'm.text', 'body': 'hi'},
                      senderId: UserId('@alice:fake'),
                      eventId: EventId('\$hi'),
                      originServerTs: DateTime.fromMillisecondsSinceEpoch(
                        1700000000000,
                      ),
                    ),
                  ],
                ),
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
    final l10n = AppLocalizations.of(tester.element(find.text('hi')));

    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 11,
    );
    await mouse.addPointer(location: tester.getCenter(find.text('hi')));
    addTearDown(mouse.removePointer);
    await tester.pumpAndSettle();

    /// Picks the emote with [tooltip] from the hover bar's reaction picker
    /// and returns the content of the reaction it sent.
    Future<Map<String, Object?>> pick(String tooltip) async {
      FakeMatrixApi.calledEndpoints.clear();
      await tester.tap(find.byTooltip(l10n.addReaction));
      await tester.pumpAndSettle();
      final picker = find.byType(EmojiPickerPanel);
      expect(picker, findsOneWidget);
      expect(
        find.descendant(of: picker, matching: find.text(l10n.emotes)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: picker, matching: find.byTooltip(':stressed_cat:')),
        findsNothing,
      );
      await tester.tap(
        find.descendant(of: picker, matching: find.byTooltip(tooltip)),
      );
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pumpAndSettle();
      }
      expect(find.byType(EmojiPickerPanel), findsNothing);
      // The room's own send endpoint is unknown to FakeMatrixApi, so the
      // send fails, but the request it made is recorded.
      final sent = FakeMatrixApi.calledEndpoints.entries
          .where((e) => e.key.contains('/send/m.reaction/'))
          .expand((e) => e.value)
          .single;
      return jsonDecode(sent as String) as Map<String, Object?>;
    }

    for (final (name, url) in [
      ('partyparrot', 'mxc://fake/partyparrot'),
      ('cat', 'mxc://fake/cat'),
    ]) {
      expect(await pick(':$name:'), {
        'm.relates_to': {
          'rel_type': 'm.annotation',
          'event_id': '\$hi',
          'key': url,
        },
        'shortcode': ':$name:',
        'com.beeper.reaction.shortcode': ':$name:',
      });
    }

    // Drain in-flight SDK work before the harness checks for stray timers.
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump(const Duration(seconds: 31));
    await tester.runAsync(() => client.dispose(closeDatabase: false));
  });
}
