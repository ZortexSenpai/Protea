// Mentions end to end in the room page: picked from the suggestions, sent
// as links plus m.mentions, kept through an edit, pinging a reply's author
// only when asked, and shown as pills with the members' current names.
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:protea/l10n/generated/app_localizations.dart';
import 'package:protea/src/mentions.dart';
import 'package:protea/src/pages/room_page.dart';
import 'package:protea/src/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_client.dart';

const _alice = '@alice:example.org';
const _alina = '@alina:example.org';

MatrixEvent _member(String userId, String name) => MatrixEvent(
  type: EventTypes.RoomMember,
  stateKey: userId,
  senderId: UserId(userId),
  eventId: EventId('\$member$name'),
  originServerTs: DateTime.fromMillisecondsSinceEpoch(1700000000000),
  content: {'membership': 'join', 'displayname': name},
);

MatrixEvent _message(
  String eventId,
  Map<String, Object?> content,
  String sender,
  int ts,
) => MatrixEvent(
  type: EventTypes.Message,
  content: content,
  senderId: UserId(sender),
  eventId: EventId(eventId),
  originServerTs: DateTime.fromMillisecondsSinceEpoch(1700000000000 + ts),
);

void main() {
  testWidgets('mentions from suggestion to sent event, edit and reply', (
    tester,
  ) async {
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
                state: [_member(_alice, 'Alice'), _member(_alina, 'Alina')],
                timeline: TimelineUpdate(
                  events: [
                    _message(
                      '\$hello',
                      {'msgtype': 'm.text', 'body': 'hello'},
                      _alice,
                      0,
                    ),
                    // Sent by Cinny with Alice's old name; m.mentions
                    // notifies the whole room.
                    _message(
                      '\$ping',
                      {
                        'msgtype': 'm.text',
                        'body': 'yo @alice:example.org @room',
                        'format': 'org.matrix.custom.html',
                        'formatted_body':
                            'yo <a href="https://matrix.to/#/@alice:example.org">@Ally</a> @room',
                        'm.mentions': {
                          'user_ids': [_alice],
                          'room': true,
                        },
                      },
                      _alina,
                      1000,
                    ),
                    // An own message mentioning Alina, to edit.
                    _message(
                      '\$mine',
                      {
                        'msgtype': 'm.text',
                        'body': 'see @Alina',
                        'format': 'org.matrix.custom.html',
                        'formatted_body':
                            'see <a href="https://matrix.to/#/@alina:example.org">@Alina</a>',
                        'm.mentions': {
                          'user_ids': [_alina],
                        },
                      },
                      fakeUserId,
                      2000,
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
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await settle();
    final l10n = AppLocalizations.of(tester.element(find.byType(RoomPage)));
    final composer = find.byWidgetPredicate(
      (widget) =>
          widget is TextField && widget.decoration?.hintText == l10n.message,
    );
    final editor = find.byWidgetPredicate(
      (widget) =>
          widget is TextField &&
          widget.decoration?.hintText != l10n.message &&
          widget.controller is MentionTextEditingController,
    );
    MentionTextEditingController controllerOf(Finder finder) =>
        tester.widget<TextField>(finder).controller!
            as MentionTextEditingController;
    Future<List<Event>> sent() async => [
      for (final event in (await tester.runAsync(
        () => client.database.getEventList(room),
      ))!)
        if (event.senderId == client.userID) event,
    ];

    // The pill shows Alice's current name, not the one in the link, and
    // the @room of a message whose m.mentions says so is a pill too.
    expect(find.text('@Alice'), findsOneWidget);
    expect(find.text('@Ally'), findsNothing);
    expect(find.text('@room'), findsOneWidget);

    // "@ali" suggests both members; arrows move, Tab picks.
    await tester.enterText(composer, 'hey @ali');
    await tester.pump();
    expect(find.text(_alice), findsOneWidget);
    expect(find.text(_alina), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await settle();
    expect(find.text(_alina), findsNothing);
    final composing = controllerOf(composer);
    expect(composing.text, 'hey @Alina ');
    expect(composing.mentions.single.id, _alina);

    // Typing on keeps the mention; Enter sends it as a link + m.mentions.
    tester.testTextInput.enterText('hey @Alina hi');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle();
    // (The fake server refuses sends to this room, so they end up failed;
    // what matters here is the content.)
    final message = (await sent()).singleWhere(
      (event) => event.content['body'] == 'hey @Alina hi',
    );
    expect(message.content['body'], 'hey @Alina hi');
    expect(
      message.content['formatted_body'],
      'hey <a href="https://matrix.to/#/@alina:example.org">@Alina</a> hi',
    );
    expect(message.content['m.mentions'], {
      'user_ids': [_alina],
    });

    // Editing brings the mention back as a mention (arrow up skips the
    // failed send); the edit doesn't notify Alina a second time.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await settle();
    expect(controllerOf(editor).text, 'see @Alina');
    expect(controllerOf(editor).mentions.single.id, _alina);
    tester.testTextInput.enterText('see @Alina now');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle();
    final edit = (await sent()).singleWhere(
      (event) => event.relationshipEventId == '\$mine',
    );
    expect(edit.content['body'], '* see @Alina now');
    expect(edit.content['m.mentions'], <String, Object?>{});
    expect((edit.content['m.new_content'] as Map)['m.mentions'], {
      'user_ids': [_alina],
    });

    // A reply pings its author unless the toggle is switched off.
    await tester.tap(find.text('hello'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.reply));
    await settle();
    await tester.tap(find.byTooltip(l10n.replyMention));
    await tester.pump();
    await tester.enterText(composer, 'ok');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle();
    final reply = (await sent()).singleWhere(
      (event) => event.inReplyToEventId() == '\$hello',
    );
    expect(reply.content['m.mentions'], <String, Object?>{});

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
